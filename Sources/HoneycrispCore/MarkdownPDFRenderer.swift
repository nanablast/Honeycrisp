import Foundation
import CoreGraphics
import CoreText
import ImageIO

private extension NSAttributedString.Key {
    static let markdownCodeBackground = NSAttributedString.Key("HoneycrispMarkdownCodeBackground")
    static let markdownStrikethrough = NSAttributedString.Key("HoneycrispMarkdownStrikethrough")
    static let markdownLinkURL = NSAttributedString.Key("HoneycrispMarkdownLinkURL")
}

public enum MarkdownPDFRenderer {
    // MARK: - Block AST

    private struct StyledSpan: Equatable {
        var text: String
        var isBold: Bool = false
        var isItalic: Bool = false
        var isCode: Bool = false
        var isStrikethrough: Bool = false
        var link: URL? = nil
        var imageURL: URL? = nil
    }

    private enum ListMarker {
        case bullet(depth: Int)
        case ordered(number: Int, depth: Int)
        case task(checked: Bool, depth: Int)
    }

    private enum ColumnAlignment {
        case left, center, right
    }

    private enum MarkdownBlock {
        case heading(level: Int, spans: [StyledSpan], quoteDepth: Int, listDepth: Int)
        case paragraph(spans: [StyledSpan], quoteDepth: Int, listDepth: Int, listMarker: ListMarker?)
        case codeBlock(language: String?, code: String, quoteDepth: Int, listDepth: Int)
        case table(alignments: [ColumnAlignment], headerRow: [[StyledSpan]], bodyRows: [[[StyledSpan]]], quoteDepth: Int, listDepth: Int)
        case image(url: URL, alt: String, quoteDepth: Int, listDepth: Int)
        case thematicBreak(quoteDepth: Int, listDepth: Int)
    }

    // MARK: - Entry Point

    public static func render(
        _ request: ConversionRequest,
        directory: URL,
        progress: @escaping ConversionProgress
    ) throws -> [URL] {
        let bytes = try Data(contentsOf: request.source)
        guard bytes.count <= 20_000_000 else {
            throw ConversionError.invalidInput("Markdown-to-PDF supports text files up to 20 MB.")
        }
        guard let decoded = PDFConverter.decodeText(bytes) else {
            throw ConversionError.invalidInput("Could not decode this Markdown file. Save it as UTF-8 before making a PDF.")
        }

        try Task.checkCancellation()
        progress(0.05)

        let body = stripFrontmatter(from: decoded)
        let blocks = parseBlocks(from: body)
        try Task.checkCancellation()
        progress(0.1)

        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory)
        var mediaBox = CGRect(x: 0, y: 0, width: PDFPageWriter.defaultPortraitWidth, height: PDFPageWriter.defaultPortraitHeight)
        guard let context = CGContext(output as CFURL, mediaBox: &mediaBox, nil) else {
            throw ConversionError.failed("Could not create the PDF.")
        }

        let writer = PDFPageWriter(context: context)
        let renderer = Renderer(sourceURL: request.source, writer: writer)

        if blocks.isEmpty {
            writer.ensureOpenPage()
        } else {
            for (index, block) in blocks.enumerated() {
                try Task.checkCancellation()
                try renderer.draw(block)
                progress(0.1 + 0.85 * Double(index + 1) / Double(blocks.count))
            }
        }

        writer.finish()
        progress(1)
        return [output]
    }

    public static func renderCSV(
        _ request: ConversionRequest,
        directory: URL,
        progress: @escaping ConversionProgress
    ) throws -> [URL] {
        let bytes = try Data(contentsOf: request.source)
        guard bytes.count <= 20_000_000 else {
            throw ConversionError.invalidInput("CSV-to-PDF supports files up to 20 MB.")
        }
        guard let decoded = PDFConverter.decodeText(bytes) else {
            throw ConversionError.invalidInput("Could not decode this CSV file. Save it as UTF-8 before making a PDF.")
        }

        try Task.checkCancellation()
        progress(0.08)

        let ext = request.source.pathExtension.lowercased()
        let delimiter: Character = ext == "tsv" ? "\t" : detectDelimiter(in: decoded)
        let rows = parseDelimitedRows(decoded, delimiter: delimiter)
        try Task.checkCancellation()
        progress(0.15)

        let colCount = rows.first?.count ?? 0
        let isLandscape = colCount >= 6
        let pageWidth = isLandscape ? PDFPageWriter.defaultLandscapeWidth : PDFPageWriter.defaultPortraitWidth
        let pageHeight = isLandscape ? PDFPageWriter.defaultLandscapeHeight : PDFPageWriter.defaultPortraitHeight
        let marginX: CGFloat = isLandscape ? 36 : 44
        let marginTop: CGFloat = isLandscape ? 42 : 48
        let marginBottom: CGFloat = isLandscape ? 46 : 52

        let output = FileUtilities.outputURL(for: request.source, format: .pdf, in: directory)
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        guard let context = CGContext(output as CFURL, mediaBox: &mediaBox, nil) else {
            throw ConversionError.failed("Could not create the PDF.")
        }

        let writer = PDFPageWriter(
            context: context,
            pageWidth: pageWidth,
            pageHeight: pageHeight,
            marginX: marginX,
            marginTop: marginTop,
            marginBottom: marginBottom
        )
        let renderer = Renderer(sourceURL: request.source, writer: writer)

        guard let headerStrings = rows.first, colCount > 0 else {
            writer.ensureOpenPage()
            writer.finish()
            progress(1)
            return [output]
        }

        let bodyRawRows = Array(rows.dropFirst())
        let alignments = inferColumnAlignments(bodyRows: bodyRawRows, colCount: colCount)
        let headerRow = headerStrings.map { $0.isEmpty ? [] : [StyledSpan(text: $0)] }
        let bodyRows = bodyRawRows.map { row in
            row.map { $0.isEmpty ? [] : [StyledSpan(text: $0)] }
        }

        let tableFontSize: CGFloat = colCount > 10 ? 7.6 : (colCount >= 7 ? 8.8 : 9.8)
        let cellPadX: CGFloat = colCount > 10 ? 4.5 : 6.5

        writer.ensureOpenPage()
        try renderer.drawTable(
            alignments: alignments,
            headerRow: headerRow,
            bodyRows: bodyRows,
            quoteDepth: 0,
            listDepth: 0,
            tableFontSize: tableFontSize,
            cellPadX: cellPadX,
            rowProgress: { drawn, total in
                if drawn % 25 == 0 { try Task.checkCancellation() }
                guard total > 0 else { return }
                progress(0.15 + 0.80 * Double(drawn) / Double(total))
            }
        )

        writer.finish()
        progress(1)
        return [output]
    }

    static func detectDelimiter(in text: String) -> Character {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            var inQuotes = false
            var commas = 0
            var tabs = 0
            var semicolons = 0
            for ch in line {
                if ch == "\"" {
                    inQuotes.toggle()
                } else if !inQuotes {
                    if ch == "," { commas += 1 }
                    else if ch == "\t" { tabs += 1 }
                    else if ch == ";" { semicolons += 1 }
                }
            }
            if commas > 0 { return "," }
            if tabs > 0 { return "\t" }
            if semicolons > 0 { return ";" }
            return ","
        }
        return ","
    }

    static func parseDelimitedRows(_ text: String, delimiter: Character) -> [[String]] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty else { return [] }

        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false
        var atFieldStart = true

        var index = normalized.startIndex
        while index < normalized.endIndex {
            let ch = normalized[index]
            let nextIndex = normalized.index(after: index)

            if inQuotes {
                if ch == "\"" {
                    if nextIndex < normalized.endIndex, normalized[nextIndex] == "\"" {
                        currentField.append("\"")
                        index = normalized.index(after: nextIndex)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    currentField.append(ch)
                }
            } else {
                if atFieldStart && ch == "\"" {
                    inQuotes = true
                    atFieldStart = false
                } else if ch == delimiter {
                    currentRow.append(currentField)
                    currentField = ""
                    atFieldStart = true
                } else if ch == "\n" {
                    currentRow.append(currentField)
                    rows.append(currentRow)
                    currentRow = []
                    currentField = ""
                    atFieldStart = true
                } else {
                    currentField.append(ch)
                    atFieldStart = false
                }
            }
            index = nextIndex
        }

        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            rows.append(currentRow)
        }

        while let last = rows.last, last.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            rows.removeLast()
        }

        let colCount = rows.map(\.count).max() ?? 0
        guard colCount > 0 else { return [] }
        return rows.map { row in
            row.count == colCount ? row : row + Array(repeating: "", count: colCount - row.count)
        }
    }

    private static func inferColumnAlignments(bodyRows: [[String]], colCount: Int) -> [ColumnAlignment] {
        guard !bodyRows.isEmpty else { return Array(repeating: .left, count: colCount) }
        let sampleRows = bodyRows.prefix(200)
        return (0..<colCount).map { col in
            var nonEmpty = 0
            var numeric = 0
            for row in sampleRows where col < row.count {
                let trimmed = row[col].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                nonEmpty += 1
                if isNumericCell(trimmed) {
                    numeric += 1
                }
            }
            guard nonEmpty > 0 else { return .left }
            return Double(numeric) / Double(nonEmpty) >= 0.8 ? .right : .left
        }
    }

    private static func isNumericCell(_ value: String) -> Bool {
        var slice = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slice.isEmpty else { return false }
        if slice.first == "+" || slice.first == "-" { slice.removeFirst() }
        if let first = slice.first, "$€£¥".contains(first) { slice.removeFirst() }
        if slice.first == "+" || slice.first == "-" { slice.removeFirst() }
        if let last = slice.last, "%‰".contains(last) { slice.removeLast() }
        slice = slice.trimmingCharacters(in: .whitespaces)
        guard !slice.isEmpty else { return false }

        var digitCount = 0
        var dotCount = 0
        for ch in slice {
            if ch >= "0" && ch <= "9" {
                digitCount += 1
            } else if ch == "." {
                dotCount += 1
                if dotCount > 1 { return false }
            } else if ch != "," {
                return false
            }
        }
        return digitCount > 0
    }

    // MARK: - Stage A: Markdown Parsing

    private static func stripFrontmatter(from text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else { return normalized }
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let searchLimit = min(lines.count, 50)
        var closingIndex: Int?
        var hasKeyValue = false
        for index in 1..<searchLimit {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIndex = index
                break
            }
            if !trimmed.isEmpty, !trimmed.hasPrefix("#"), trimmed.contains(":") {
                hasKeyValue = true
            }
        }
        guard let close = closingIndex, hasKeyValue else { return normalized }
        return lines[(close + 1)...].joined(separator: "\n")
    }

    private struct TableAccumulator {
        let tableIdentity: Int
        let alignments: [ColumnAlignment]
        let quoteDepth: Int
        let listDepth: Int
        var headerRow: [[StyledSpan]]
        var bodyRowsByIdentity: [(identity: Int, cells: [[StyledSpan]])] = []

        init(
            tableIdentity: Int,
            columns: [PresentationIntent.TableColumn],
            quoteDepth: Int,
            listDepth: Int
        ) {
            self.tableIdentity = tableIdentity
            self.alignments = columns.map { col in
                switch col.alignment {
                case .center: return .center
                case .right: return .right
                default: return .left
                }
            }
            self.quoteDepth = quoteDepth
            self.listDepth = listDepth
            self.headerRow = Array(repeating: [], count: max(1, columns.count))
        }

        mutating func append(spans: [StyledSpan], columnIndex: Int, isHeader: Bool, rowIdentity: Int) {
            guard columnIndex >= 0 else { return }
            let neededCols = max(alignments.count, columnIndex + 1)
            if isHeader {
                while headerRow.count < neededCols { headerRow.append([]) }
                headerRow[columnIndex].append(contentsOf: spans)
            } else {
                if let idx = bodyRowsByIdentity.firstIndex(where: { $0.identity == rowIdentity }) {
                    while bodyRowsByIdentity[idx].cells.count < neededCols { bodyRowsByIdentity[idx].cells.append([]) }
                    bodyRowsByIdentity[idx].cells[columnIndex].append(contentsOf: spans)
                } else {
                    var newCells = Array(repeating: [StyledSpan](), count: neededCols)
                    newCells[columnIndex] = spans
                    bodyRowsByIdentity.append((identity: rowIdentity, cells: newCells))
                }
            }
        }

        func finalize() -> MarkdownBlock {
            .table(
                alignments: alignments,
                headerRow: headerRow,
                bodyRows: bodyRowsByIdentity.map(\.cells),
                quoteDepth: quoteDepth,
                listDepth: listDepth
            )
        }
    }

    private enum PendingLeaf {
        case heading(identity: Int, level: Int, spans: [StyledSpan], quoteDepth: Int, listDepth: Int)
        case paragraph(identity: Int, spans: [StyledSpan], quoteDepth: Int, listDepth: Int, listMarker: ListMarker?)
        case codeBlock(identity: Int, language: String?, code: String, quoteDepth: Int, listDepth: Int)
        case table(TableAccumulator)
    }

    private static func parseBlocks(from markdown: String) -> [MarkdownBlock] {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        guard let attributed = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(
                allowsExtendedAttributes: true,
                interpretedSyntax: .full
            )
        ) else {
            return [.paragraph(spans: [StyledSpan(text: markdown)], quoteDepth: 0, listDepth: 0, listMarker: nil)]
        }

        var blocks: [MarkdownBlock] = []
        var pending: PendingLeaf?
        var seenListItemIDs: Set<Int> = []

        func flushPending() {
            guard let current = pending else { return }
            pending = nil
            switch current {
            case .heading(_, let level, let spans, let quoteDepth, let listDepth):
                blocks.append(.heading(level: level, spans: spans, quoteDepth: quoteDepth, listDepth: listDepth))
            case .paragraph(_, let spans, let quoteDepth, let listDepth, let marker):
                let meaningful = spans.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.imageURL != nil }
                if meaningful.count == 1, let only = meaningful.first, let imgURL = only.imageURL, marker == nil {
                    blocks.append(.image(url: imgURL, alt: only.text, quoteDepth: quoteDepth, listDepth: listDepth))
                } else {
                    var cleanSpans = spans
                    var finalMarker = marker
                    if case .bullet(let depth)? = finalMarker {
                        if let taskCheck = extractTaskPrefix(from: &cleanSpans) {
                            finalMarker = .task(checked: taskCheck, depth: depth)
                        }
                    }
                    blocks.append(.paragraph(spans: cleanSpans, quoteDepth: quoteDepth, listDepth: listDepth, listMarker: finalMarker))
                }
            case .codeBlock(_, let language, let code, let quoteDepth, let listDepth):
                blocks.append(.codeBlock(language: language, code: code, quoteDepth: quoteDepth, listDepth: listDepth))
            case .table(let accumulator):
                blocks.append(accumulator.finalize())
            }
        }

        for run in attributed.runs {
            let rawText = String(attributed[run.range].characters)
            let inline = run.inlinePresentationIntent ?? []
            let spanText = inline.contains(.lineBreak) ? "\n" : rawText
            let span = StyledSpan(
                text: spanText,
                isBold: inline.contains(.stronglyEmphasized),
                isItalic: inline.contains(.emphasized),
                isCode: inline.contains(.code),
                isStrikethrough: inline.contains(.strikethrough),
                link: run.link,
                imageURL: run.imageURL
            )

            let components = run.presentationIntent?.components ?? []
            let quoteDepth = components.reduce(into: 0) { count, comp in
                if case .blockQuote = comp.kind { count += 1 }
            }
            let listDepth = components.reduce(into: 0) { count, comp in
                switch comp.kind {
                case .unorderedList, .orderedList: count += 1
                default: break
                }
            }

            if components.contains(where: { if case .thematicBreak = $0.kind { return true }; return false }) {
                flushPending()
                blocks.append(.thematicBreak(quoteDepth: quoteDepth, listDepth: listDepth))
                continue
            }

            if let tableComp = components.first(where: { if case .table = $0.kind { return true }; return false }),
               case .table(let columns) = tableComp.kind {
                let colIndex = components.compactMap { comp -> Int? in
                    if case .tableCell(let idx) = comp.kind { return idx }
                    return nil
                }.first ?? 0

                let isHeaderRow: Bool
                let rowIdentity: Int
                if let headerRow = components.first(where: { if case .tableHeaderRow = $0.kind { return true }; return false }) {
                    isHeaderRow = true
                    rowIdentity = headerRow.identity
                } else if let bodyRow = components.first(where: { if case .tableRow = $0.kind { return true }; return false }) {
                    isHeaderRow = false
                    rowIdentity = bodyRow.identity
                } else {
                    isHeaderRow = false
                    rowIdentity = 0
                }

                if case .table(var acc) = pending, acc.tableIdentity == tableComp.identity {
                    acc.append(spans: [span], columnIndex: colIndex, isHeader: isHeaderRow, rowIdentity: rowIdentity)
                    pending = .table(acc)
                } else {
                    flushPending()
                    var acc = TableAccumulator(
                        tableIdentity: tableComp.identity,
                        columns: columns,
                        quoteDepth: quoteDepth,
                        listDepth: listDepth
                    )
                    acc.append(spans: [span], columnIndex: colIndex, isHeader: isHeaderRow, rowIdentity: rowIdentity)
                    pending = .table(acc)
                }
                continue
            }

            guard let leaf = components.first else {
                flushPending()
                if !spanText.isEmpty {
                    blocks.append(.paragraph(spans: [span], quoteDepth: quoteDepth, listDepth: listDepth, listMarker: nil))
                }
                continue
            }

            switch leaf.kind {
            case .header(let level):
                if case .heading(let existingID, let existingLevel, var spans, let qd, let ld) = pending, existingID == leaf.identity {
                    spans.append(span)
                    pending = .heading(identity: existingID, level: existingLevel, spans: spans, quoteDepth: qd, listDepth: ld)
                } else {
                    flushPending()
                    pending = .heading(identity: leaf.identity, level: level, spans: [span], quoteDepth: quoteDepth, listDepth: listDepth)
                }

            case .codeBlock(let languageHint):
                if case .codeBlock(let existingID, let lang, var code, let qd, let ld) = pending, existingID == leaf.identity {
                    code += rawText
                    pending = .codeBlock(identity: existingID, language: lang, code: code, quoteDepth: qd, listDepth: ld)
                } else {
                    flushPending()
                    pending = .codeBlock(identity: leaf.identity, language: languageHint, code: rawText, quoteDepth: quoteDepth, listDepth: listDepth)
                }

            case .paragraph:
                if case .paragraph(let existingID, var spans, let qd, let ld, let marker) = pending, existingID == leaf.identity {
                    spans.append(span)
                    pending = .paragraph(identity: existingID, spans: spans, quoteDepth: qd, listDepth: ld, listMarker: marker)
                } else {
                    flushPending()
                    let marker = listMarkerForRun(components: components, seenListItemIDs: &seenListItemIDs, listDepth: listDepth)
                    pending = .paragraph(identity: leaf.identity, spans: [span], quoteDepth: quoteDepth, listDepth: listDepth, listMarker: marker)
                }

            default:
                flushPending()
                blocks.append(.paragraph(spans: [span], quoteDepth: quoteDepth, listDepth: listDepth, listMarker: nil))
            }
        }

        flushPending()
        return blocks
    }

    private static func listMarkerForRun(
        components: [PresentationIntent.IntentType],
        seenListItemIDs: inout Set<Int>,
        listDepth: Int
    ) -> ListMarker? {
        guard let itemIndex = components.firstIndex(where: {
            if case .listItem = $0.kind { return true }
            return false
        }) else {
            return nil
        }
        let itemComp = components[itemIndex]
        guard case .listItem(let ordinal) = itemComp.kind else { return nil }
        guard !seenListItemIDs.contains(itemComp.identity) else { return nil }
        seenListItemIDs.insert(itemComp.identity)

        for comp in components[(itemIndex + 1)...] {
            switch comp.kind {
            case .orderedList:
                return .ordered(number: ordinal, depth: listDepth)
            case .unorderedList:
                return .bullet(depth: listDepth)
            default:
                continue
            }
        }
        return .bullet(depth: listDepth)
    }

    private static func extractTaskPrefix(from spans: inout [StyledSpan]) -> Bool? {
        guard let firstIndex = spans.firstIndex(where: { !$0.text.isEmpty }) else { return nil }
        let first = spans[firstIndex]
        guard !first.isCode else { return nil }
        if first.text.hasPrefix("[x] ") || first.text.hasPrefix("[X] ") {
            spans[firstIndex].text = String(first.text.dropFirst(4))
            return true
        }
        if first.text.hasPrefix("[ ] ") {
            spans[firstIndex].text = String(first.text.dropFirst(4))
            return false
        }
        return nil
    }

    // MARK: - Stage B: CoreText + CoreGraphics Rendering

    private final class PDFPageWriter {
        static let defaultPortraitWidth: CGFloat = 595.28
        static let defaultPortraitHeight: CGFloat = 841.89
        static let defaultLandscapeWidth: CGFloat = 841.89
        static let defaultLandscapeHeight: CGFloat = 595.28

        let pageWidth: CGFloat
        let pageHeight: CGFloat
        let marginX: CGFloat
        let marginTop: CGFloat
        let marginBottom: CGFloat
        var contentWidth: CGFloat { pageWidth - marginX * 2 }
        var maxY: CGFloat { pageHeight - marginBottom }

        let context: CGContext
        private(set) var cursorY: CGFloat
        private var pageNumber = 0
        private var hasOpenPage = false

        init(
            context: CGContext,
            pageWidth: CGFloat = defaultPortraitWidth,
            pageHeight: CGFloat = defaultPortraitHeight,
            marginX: CGFloat = 48,
            marginTop: CGFloat = 52,
            marginBottom: CGFloat = 54
        ) {
            self.context = context
            self.pageWidth = pageWidth
            self.pageHeight = pageHeight
            self.marginX = marginX
            self.marginTop = marginTop
            self.marginBottom = marginBottom
            self.cursorY = marginTop
        }

        func pdfY(_ topDownY: CGFloat) -> CGFloat {
            pageHeight - topDownY
        }

        func pdfRect(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: pageHeight - rect.maxY, width: rect.width, height: rect.height)
        }

        func ensureOpenPage() {
            if !hasOpenPage { beginNewPage() }
        }

        func beginNewPage() {
            if hasOpenPage { endCurrentPage() }
            pageNumber += 1
            context.beginPDFPage(nil)
            hasOpenPage = true
            cursorY = marginTop
        }

        func advanceCursor(to newY: CGFloat) {
            cursorY = newY
        }

        func addSpacing(_ points: CGFloat) {
            guard hasOpenPage, cursorY > marginTop else { return }
            cursorY = min(maxY, cursorY + points)
        }

        func finish() {
            if !hasOpenPage { beginNewPage() }
            endCurrentPage()
            context.closePDF()
        }

        private func endCurrentPage() {
            drawPageFooter()
            context.endPDFPage()
            hasOpenPage = false
        }

        private func drawPageFooter() {
            let font = Renderer.makeFont(size: 9, bold: false, italic: false, monospace: false)
            let footer = NSAttributedString(string: "\(pageNumber)", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): Renderer.mutedColor
            ])
            let line = CTLineCreateWithAttributedString(footer)
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            context.saveGState()
            context.textMatrix = .identity
            context.textPosition = CGPoint(
                x: (pageWidth - lineWidth) / 2,
                y: pdfY(pageHeight - 26)
            )
            CTLineDraw(line, context)
            context.restoreGState()
        }
    }

    private struct MeasuredLine {
        let line: CTLine
        let ascent: CGFloat
        let descent: CGFloat
        let leading: CGFloat
        let width: CGFloat
        let lineHeight: CGFloat
    }

    private struct Renderer {
        static let bodyTextColor = CGColor(gray: 0.13, alpha: 1)
        static let headingColor = CGColor(gray: 0.08, alpha: 1)
        static let mutedColor = CGColor(gray: 0.45, alpha: 1)
        static let linkColor = CGColor(red: 0.06, green: 0.37, blue: 0.72, alpha: 1)
        static let inlineCodeTextColor = CGColor(red: 0.16, green: 0.19, blue: 0.25, alpha: 1)
        static let inlineCodeFillColor = CGColor(red: 0.93, green: 0.945, blue: 0.965, alpha: 1)
        static let codeBlockFillColor = CGColor(red: 0.965, green: 0.973, blue: 0.982, alpha: 1)
        static let borderColor = CGColor(red: 0.84, green: 0.87, blue: 0.90, alpha: 1)
        static let quoteFillColor = CGColor(red: 0.972, green: 0.976, blue: 0.985, alpha: 1)
        static let quoteBarColor = CGColor(red: 0.77, green: 0.80, blue: 0.84, alpha: 1)
        static let tableHeaderFillColor = CGColor(red: 0.945, green: 0.955, blue: 0.97, alpha: 1)
        static let tableStripeFillColor = CGColor(red: 0.982, green: 0.986, blue: 0.992, alpha: 1)
        static let accentColor = CGColor(red: 0.85, green: 0.42, blue: 0.15, alpha: 1)

        let sourceURL: URL
        let writer: PDFPageWriter

        static func makeFont(size: CGFloat, bold: Bool, italic: Bool, monospace: Bool) -> CTFont {
            let primaryName: String
            let fallbackName: String
            if monospace {
                primaryName = "Menlo-Regular"
                fallbackName = "PingFangSC-Regular"
            } else if bold && italic {
                primaryName = "HelveticaNeue-BoldItalic"
                fallbackName = "PingFangSC-Semibold"
            } else if bold {
                primaryName = "HelveticaNeue-Bold"
                fallbackName = "PingFangSC-Semibold"
            } else if italic {
                primaryName = "HelveticaNeue-Italic"
                fallbackName = "PingFangSC-Regular"
            } else {
                primaryName = "HelveticaNeue"
                fallbackName = "PingFangSC-Regular"
            }
            let fallback = CTFontCreateWithName(fallbackName as CFString, size, nil)
            let descriptor = CTFontDescriptorCreateWithAttributes([
                kCTFontNameAttribute: primaryName,
                kCTFontCascadeListAttribute: [CTFontCopyFontDescriptor(fallback)]
            ] as CFDictionary)
            return CTFontCreateWithFontDescriptor(descriptor, size, nil)
        }

        func draw(_ block: MarkdownBlock) throws {
            writer.ensureOpenPage()
            switch block {
            case .heading(let level, let spans, let quoteDepth, let listDepth):
                drawHeading(level: level, spans: spans, quoteDepth: quoteDepth, listDepth: listDepth)
            case .paragraph(let spans, let quoteDepth, let listDepth, let listMarker):
                drawParagraph(spans: spans, quoteDepth: quoteDepth, listDepth: listDepth, marker: listMarker)
            case .codeBlock(let language, let code, let quoteDepth, let listDepth):
                drawCodeBlock(language: language, code: code, quoteDepth: quoteDepth, listDepth: listDepth)
            case .table(let alignments, let headerRow, let bodyRows, let quoteDepth, let listDepth):
                try drawTable(alignments: alignments, headerRow: headerRow, bodyRows: bodyRows, quoteDepth: quoteDepth, listDepth: listDepth)
            case .image(let url, let alt, let quoteDepth, let listDepth):
                drawImage(url: url, alt: alt, quoteDepth: quoteDepth, listDepth: listDepth)
            case .thematicBreak(let quoteDepth, let listDepth):
                drawThematicBreak(quoteDepth: quoteDepth, listDepth: listDepth)
            }
        }

        // MARK: Indentation Helpers

        private func contentGeometry(quoteDepth: Int, listDepth: Int) -> (quoteLeft: CGFloat, textX: CGFloat, width: CGFloat) {
            let quoteOffset = CGFloat(min(quoteDepth, 4)) * 14
            let quoteLeft = writer.marginX + max(0, quoteOffset - 14)
            let listOffset = CGFloat(min(listDepth, 5)) * 18
            let innerQuotePadding: CGFloat = quoteDepth > 0 ? 10 : 0
            let textX = writer.marginX + quoteOffset + innerQuotePadding + listOffset
            let rightEdge = writer.pageWidth - writer.marginX - (quoteDepth > 0 ? 8 : 0)
            return (quoteLeft, textX, max(80, rightEdge - textX))
        }

        private func drawQuoteDecorationIfNeeded(quoteDepth: Int, quoteLeft: CGFloat, topY: CGFloat, bottomY: CGFloat) {
            guard quoteDepth > 0, bottomY > topY else { return }
            let ctx = writer.context
            let bgRect = CGRect(
                x: quoteLeft,
                y: topY,
                width: (writer.pageWidth - writer.marginX) - quoteLeft,
                height: bottomY - topY
            )
            ctx.saveGState()
            ctx.setFillColor(Self.quoteFillColor)
            ctx.fill(writer.pdfRect(bgRect))
            for level in 0..<min(quoteDepth, 4) {
                let barX = writer.marginX + CGFloat(level) * 14
                let barRect = CGRect(x: barX, y: topY, width: 3, height: bottomY - topY)
                ctx.setFillColor(Self.quoteBarColor)
                ctx.fill(writer.pdfRect(barRect))
            }
            ctx.restoreGState()
        }

        // MARK: Text Layout & Drawing

        private func makeAttributedString(
            from spans: [StyledSpan],
            baseSize: CGFloat,
            baseBold: Bool,
            baseColor: CGColor
        ) -> NSAttributedString {
            let result = NSMutableAttributedString()
            for span in spans where !span.text.isEmpty {
                let font = Self.makeFont(
                    size: span.isCode ? max(9, baseSize * 0.9) : baseSize,
                    bold: baseBold || span.isBold,
                    italic: span.isItalic,
                    monospace: span.isCode
                )
                let color: CGColor
                if span.link != nil {
                    color = Self.linkColor
                } else if span.isCode {
                    color = Self.inlineCodeTextColor
                } else {
                    color = baseColor
                }
                var attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
                ]
                if span.isCode {
                    attrs[.markdownCodeBackground] = true
                }
                if span.isStrikethrough {
                    attrs[.markdownStrikethrough] = true
                }
                if let link = span.link {
                    attrs[.markdownLinkURL] = link
                    attrs[NSAttributedString.Key(kCTUnderlineStyleAttributeName as String)] = CTUnderlineStyle.single.rawValue
                }
                result.append(NSAttributedString(string: span.text, attributes: attrs))
            }
            return result
        }

        private func splitOnNewlines(_ attributed: NSAttributedString) -> [NSAttributedString] {
            let nsString = attributed.string as NSString
            if nsString.length == 0 { return [NSAttributedString(string: "")] }
            var segments: [NSAttributedString] = []
            var start = 0
            while start <= nsString.length {
                let range = nsString.range(of: "\n", options: [], range: NSRange(location: start, length: nsString.length - start))
                if range.location == NSNotFound {
                    segments.append(attributed.attributedSubstring(from: NSRange(location: start, length: nsString.length - start)))
                    break
                } else {
                    segments.append(attributed.attributedSubstring(from: NSRange(location: start, length: range.location - start)))
                    start = range.location + range.length
                }
            }
            return segments
        }

        private func wrapLines(
            _ attributed: NSAttributedString,
            width: CGFloat,
            baseFont: CTFont,
            lineSpacing: CGFloat
        ) -> [MeasuredLine] {
            let baseAscent = CTFontGetAscent(baseFont)
            let baseDescent = CTFontGetDescent(baseFont)
            let minLineHeight = ceil(baseAscent + baseDescent + lineSpacing)
            let segments = splitOnNewlines(attributed)
            var lines: [MeasuredLine] = []

            for segment in segments {
                if segment.length == 0 {
                    let blank = NSAttributedString(string: " ", attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): baseFont
                    ])
                    let line = CTLineCreateWithAttributedString(blank)
                    lines.append(MeasuredLine(
                        line: line,
                        ascent: baseAscent,
                        descent: baseDescent,
                        leading: 0,
                        width: 0,
                        lineHeight: minLineHeight
                    ))
                    continue
                }

                let typesetter = CTTypesetterCreateWithAttributedString(segment)
                var offset = 0
                while offset < segment.length {
                    let count = CTTypesetterSuggestLineBreak(typesetter, offset, Double(width))
                    let safeCount = max(1, count)
                    let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: safeCount))
                    var ascent: CGFloat = 0
                    var descent: CGFloat = 0
                    var leading: CGFloat = 0
                    let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                    let effectiveAscent = max(baseAscent, ascent)
                    let effectiveDescent = max(baseDescent, descent)
                    let lineHeight = max(minLineHeight, ceil(effectiveAscent + effectiveDescent + leading + lineSpacing))
                    lines.append(MeasuredLine(
                        line: line,
                        ascent: effectiveAscent,
                        descent: effectiveDescent,
                        leading: leading,
                        width: lineWidth,
                        lineHeight: lineHeight
                    ))
                    offset += safeCount
                }
            }
            return lines
        }

        private func drawMeasuredLine(_ measured: MeasuredLine, x: CGFloat, topY: CGFloat) {
            let ctx = writer.context
            let baselineTopDownY = topY + measured.ascent
            let runs = CTLineGetGlyphRuns(measured.line) as? [CTRun] ?? []

            // 1. Draw inline code pill backgrounds before drawing glyphs
            for run in runs {
                let attrs = CTRunGetAttributes(run) as NSDictionary
                guard (attrs[NSAttributedString.Key.markdownCodeBackground.rawValue] as? Bool) == true else { continue }
                var runAscent: CGFloat = 0
                var runDescent: CGFloat = 0
                var runLeading: CGFloat = 0
                let runWidth = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &runAscent, &runDescent, &runLeading))
                let firstIdx = CTRunGetStringRange(run).location
                let offset = CTLineGetOffsetForStringIndex(measured.line, firstIdx, nil)
                let bgTopDown = CGRect(
                    x: x + offset - 2,
                    y: baselineTopDownY - runAscent - 1,
                    width: max(4, runWidth + 4),
                    height: max(4, runAscent + runDescent + 2)
                )
                ctx.saveGState()
                ctx.setFillColor(Self.inlineCodeFillColor)
                let pillPath = CGPath(roundedRect: writer.pdfRect(bgTopDown), cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(pillPath)
                ctx.fillPath()
                ctx.restoreGState()
            }

            // 2. Draw text glyphs
            ctx.saveGState()
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: x, y: writer.pdfY(baselineTopDownY))
            CTLineDraw(measured.line, ctx)
            ctx.restoreGState()

            // 3. Draw strikethrough and clickable URL annotations
            for run in runs {
                let attrs = CTRunGetAttributes(run) as NSDictionary
                let isStrike = (attrs[NSAttributedString.Key.markdownStrikethrough.rawValue] as? Bool) == true
                let linkURL = attrs[NSAttributedString.Key.markdownLinkURL.rawValue] as? URL
                guard isStrike || linkURL != nil else { continue }

                var runAscent: CGFloat = 0
                var runDescent: CGFloat = 0
                var runLeading: CGFloat = 0
                let runWidth = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &runAscent, &runDescent, &runLeading))
                guard runWidth > 0 else { continue }
                let firstIdx = CTRunGetStringRange(run).location
                let offset = CTLineGetOffsetForStringIndex(measured.line, firstIdx, nil)

                if isStrike {
                    let strikeTopDownY = baselineTopDownY - runAscent * 0.34
                    let pdfYPos = writer.pdfY(strikeTopDownY)
                    ctx.saveGState()
                    ctx.setStrokeColor(Self.mutedColor)
                    ctx.setLineWidth(0.85)
                    ctx.move(to: CGPoint(x: x + offset, y: pdfYPos))
                    ctx.addLine(to: CGPoint(x: x + offset + runWidth, y: pdfYPos))
                    ctx.strokePath()
                    ctx.restoreGState()
                }

                if let linkURL,
                   ["http", "https", "mailto"].contains(linkURL.scheme?.lowercased() ?? "") {
                    let linkTopDownRect = CGRect(
                        x: x + offset,
                        y: baselineTopDownY - runAscent,
                        width: runWidth,
                        height: max(4, runAscent + runDescent)
                    )
                    ctx.setURL(linkURL as CFURL, for: writer.pdfRect(linkTopDownRect))
                }
            }
        }

        // MARK: Block Renderers

        private func drawHeading(level: Int, spans: [StyledSpan], quoteDepth: Int, listDepth: Int) {
            let sizes: [CGFloat] = [21, 17, 14.2, 12.5, 11.5, 10.5]
            let fontSize = sizes[max(0, min(sizes.count - 1, level - 1))]
            let geom = contentGeometry(quoteDepth: quoteDepth, listDepth: listDepth)
            let font = Self.makeFont(size: fontSize, bold: true, italic: false, monospace: false)
            let attr = makeAttributedString(from: spans, baseSize: fontSize, baseBold: true, baseColor: Self.headingColor)
            let lines = wrapLines(attr, width: geom.width, baseFont: font, lineSpacing: 4)
            let textHeight = lines.reduce(0) { $0 + $1.lineHeight }
            let topPadding: CGFloat = writer.cursorY > writer.marginTop ? (level <= 2 ? 14 : 10) : 0
            let ruleHeight: CGFloat = level <= 2 ? 6 : 0

            // Keep heading with at least ~32pt of the following block
            if writer.cursorY + topPadding + textHeight + ruleHeight + 30 > writer.maxY && writer.cursorY > writer.marginTop {
                writer.beginNewPage()
            } else {
                writer.addSpacing(topPadding)
            }

            let blockStartY = writer.cursorY
            for line in lines {
                if writer.cursorY + line.lineHeight > writer.maxY && writer.cursorY > writer.marginTop {
                    drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: blockStartY, bottomY: writer.cursorY)
                    writer.beginNewPage()
                }
                drawMeasuredLine(line, x: geom.textX, topY: writer.cursorY)
                writer.advanceCursor(to: writer.cursorY + line.lineHeight)
            }

            if level <= 2 {
                let lineY = writer.pdfY(writer.cursorY + 1)
                writer.context.saveGState()
                writer.context.setStrokeColor(Self.borderColor)
                writer.context.setLineWidth(level == 1 ? 0.8 : 0.5)
                writer.context.move(to: CGPoint(x: geom.textX, y: lineY))
                writer.context.addLine(to: CGPoint(x: geom.textX + geom.width, y: lineY))
                writer.context.strokePath()
                writer.context.restoreGState()
                writer.advanceCursor(to: writer.cursorY + 6)
            }

            drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: blockStartY, bottomY: writer.cursorY)
            writer.addSpacing(6)
        }

        private func drawParagraph(spans: [StyledSpan], quoteDepth: Int, listDepth: Int, marker: ListMarker?) {
            let geom = contentGeometry(quoteDepth: quoteDepth, listDepth: listDepth)
            let fontSize: CGFloat = 11.2
            let baseFont = Self.makeFont(size: fontSize, bold: false, italic: false, monospace: false)
            let attr = makeAttributedString(from: spans, baseSize: fontSize, baseBold: false, baseColor: Self.bodyTextColor)
            let lines = wrapLines(attr, width: geom.width, baseFont: baseFont, lineSpacing: 4.5)
            guard !lines.isEmpty else { return }

            var sliceStartY = writer.cursorY
            if quoteDepth > 0 && writer.cursorY + lines[0].lineHeight > writer.maxY && writer.cursorY > writer.marginTop {
                writer.beginNewPage()
                sliceStartY = writer.cursorY
            }

            for (index, line) in lines.enumerated() {
                if writer.cursorY + line.lineHeight > writer.maxY && writer.cursorY > writer.marginTop {
                    drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: sliceStartY, bottomY: writer.cursorY)
                    writer.beginNewPage()
                    sliceStartY = writer.cursorY
                }
                if index == 0, let marker {
                    drawListMarker(marker, textX: geom.textX, topY: writer.cursorY, lineAscent: line.ascent)
                }
                drawMeasuredLine(line, x: geom.textX, topY: writer.cursorY)
                writer.advanceCursor(to: writer.cursorY + line.lineHeight)
            }

            drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: sliceStartY, bottomY: writer.cursorY)
            writer.addSpacing(marker != nil ? 4.5 : 8)
        }

        private func drawListMarker(_ marker: ListMarker, textX: CGFloat, topY: CGFloat, lineAscent: CGFloat) {
            let ctx = writer.context
            let baselineTopDownY = topY + lineAscent
            switch marker {
            case .bullet(let depth):
                let bulletChars = ["•", "◦", "▪"]
                let symbol = bulletChars[max(0, (depth - 1)) % bulletChars.count]
                let font = Self.makeFont(size: 11.2, bold: true, italic: false, monospace: false)
                let attr = NSAttributedString(string: symbol, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): Self.accentColor
                ])
                let line = CTLineCreateWithAttributedString(attr)
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: textX - 13, y: writer.pdfY(baselineTopDownY))
                CTLineDraw(line, ctx)
                ctx.restoreGState()

            case .ordered(let number, _):
                let label = "\(number)."
                let font = Self.makeFont(size: 10.8, bold: false, italic: false, monospace: false)
                let attr = NSAttributedString(string: label, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): Self.mutedColor
                ])
                let line = CTLineCreateWithAttributedString(attr)
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: textX - width - 5, y: writer.pdfY(baselineTopDownY))
                CTLineDraw(line, ctx)
                ctx.restoreGState()

            case .task(let checked, _):
                let boxSize: CGFloat = 9.5
                let boxTopDown = CGRect(
                    x: textX - 15,
                    y: baselineTopDownY - lineAscent * 0.78,
                    width: boxSize,
                    height: boxSize
                )
                let boxPDF = writer.pdfRect(boxTopDown)
                let path = CGPath(roundedRect: boxPDF, cornerWidth: 2.2, cornerHeight: 2.2, transform: nil)
                ctx.saveGState()
                if checked {
                    ctx.setFillColor(Self.accentColor)
                    ctx.addPath(path)
                    ctx.fillPath()
                    ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
                    ctx.setLineWidth(1.3)
                    ctx.setLineCap(.round)
                    ctx.setLineJoin(.round)
                    ctx.move(to: CGPoint(x: boxPDF.minX + 2.2, y: boxPDF.midY - 0.3))
                    ctx.addLine(to: CGPoint(x: boxPDF.minX + 4.1, y: boxPDF.minY + 2.5))
                    ctx.addLine(to: CGPoint(x: boxPDF.maxX - 2.1, y: boxPDF.maxY - 2.6))
                    ctx.strokePath()
                } else {
                    ctx.setStrokeColor(Self.quoteBarColor)
                    ctx.setLineWidth(1.0)
                    ctx.addPath(path)
                    ctx.strokePath()
                }
                ctx.restoreGState()
            }
        }

        private func drawCodeBlock(language: String?, code: String, quoteDepth: Int, listDepth: Int) {
            let geom = contentGeometry(quoteDepth: quoteDepth, listDepth: listDepth)
            let paddingX: CGFloat = 11
            let paddingY: CGFloat = 9
            let codeWidth = max(60, geom.width - paddingX * 2)
            let trimmedCode = code.hasSuffix("\n") ? String(code.dropLast()) : code
            let fontSize: CGFloat = 9.4
            let codeFont = Self.makeFont(size: fontSize, bold: false, italic: false, monospace: true)
            let attr = NSAttributedString(string: trimmedCode, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): codeFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): Self.inlineCodeTextColor
            ])
            let wrapped = wrapLines(attr, width: codeWidth, baseFont: codeFont, lineSpacing: 3.5)
            guard !wrapped.isEmpty else { return }

            let headerBadgeHeight: CGFloat = (language?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? 14 : 0
            let minFirstChunk = paddingY * 2 + headerBadgeHeight + wrapped[0].lineHeight
            if writer.cursorY + minFirstChunk > writer.maxY && writer.cursorY > writer.marginTop {
                writer.beginNewPage()
            }

            var lineIndex = 0
            var isFirstSlice = true
            while lineIndex < wrapped.count {
                let topExtra = isFirstSlice ? headerBadgeHeight : 0
                var available = writer.maxY - writer.cursorY - paddingY * 2 - topExtra
                if available < wrapped[lineIndex].lineHeight && writer.cursorY > writer.marginTop {
                    writer.beginNewPage()
                    available = writer.maxY - writer.cursorY - paddingY * 2 - topExtra
                }

                var endIndex = lineIndex
                var textHeight: CGFloat = 0
                while endIndex < wrapped.count {
                    let h = wrapped[endIndex].lineHeight
                    if endIndex > lineIndex && textHeight + h > available {
                        break
                    }
                    textHeight += h
                    endIndex += 1
                }

                let boxTopY = writer.cursorY
                let boxHeight = paddingY * 2 + topExtra + textHeight
                let boxTopDown = CGRect(x: geom.textX, y: boxTopY, width: geom.width, height: boxHeight)
                let boxPDF = writer.pdfRect(boxTopDown)
                let ctx = writer.context
                ctx.saveGState()
                let bgPath = CGPath(roundedRect: boxPDF, cornerWidth: 6, cornerHeight: 6, transform: nil)
                ctx.setFillColor(Self.codeBlockFillColor)
                ctx.addPath(bgPath)
                ctx.fillPath()
                ctx.setStrokeColor(Self.borderColor)
                ctx.setLineWidth(0.6)
                ctx.addPath(bgPath)
                ctx.strokePath()
                ctx.restoreGState()

                if isFirstSlice, let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
                    let badgeFont = Self.makeFont(size: 8.2, bold: true, italic: false, monospace: true)
                    let badgeAttr = NSAttributedString(string: lang.uppercased(), attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): badgeFont,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): Self.mutedColor
                    ])
                    let badgeLine = CTLineCreateWithAttributedString(badgeAttr)
                    let badgeWidth = CGFloat(CTLineGetTypographicBounds(badgeLine, nil, nil, nil))
                    ctx.saveGState()
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(
                        x: boxTopDown.maxX - paddingX - badgeWidth,
                        y: writer.pdfY(boxTopY + paddingY + 7)
                    )
                    CTLineDraw(badgeLine, ctx)
                    ctx.restoreGState()
                }

                var y = boxTopY + paddingY + topExtra
                for idx in lineIndex..<endIndex {
                    drawMeasuredLine(wrapped[idx], x: geom.textX + paddingX, topY: y)
                    y += wrapped[idx].lineHeight
                }

                let bottomY = boxTopY + boxHeight
                drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: boxTopY, bottomY: bottomY)
                writer.advanceCursor(to: bottomY)

                lineIndex = endIndex
                isFirstSlice = false
                if lineIndex < wrapped.count {
                    writer.beginNewPage()
                }
            }
            writer.addSpacing(9)
        }

        func drawTable(
            alignments: [ColumnAlignment],
            headerRow: [[StyledSpan]],
            bodyRows: [[[StyledSpan]]],
            quoteDepth: Int,
            listDepth: Int,
            tableFontSize: CGFloat = 10.0,
            cellPadX: CGFloat = 7,
            rowProgress: ((Int, Int) throws -> Void)? = nil
        ) throws {
            let colCount = max(
                alignments.count,
                headerRow.count,
                bodyRows.map(\.count).max() ?? 0
            )
            guard colCount > 0 else { return }
            let normalizedAlignments = (0..<colCount).map { $0 < alignments.count ? alignments[$0] : .left }

            let geom = contentGeometry(quoteDepth: quoteDepth, listDepth: listDepth)
            let cellPadY: CGFloat = 5
            let regularFont = Self.makeFont(size: tableFontSize, bold: false, italic: false, monospace: false)
            let boldFont = Self.makeFont(size: tableFontSize, bold: true, italic: false, monospace: false)

            // Sample header + first 200 body rows when allocating proportional column widths
            var maxWidths = Array(repeating: CGFloat(36), count: colCount)
            let sampledRows = [headerRow] + Array(bodyRows.prefix(200))
            for (rowIdx, row) in sampledRows.enumerated() {
                let isHeader = (rowIdx == 0)
                for col in 0..<colCount {
                    let spans = col < row.count ? row[col] : []
                    let attr = makeAttributedString(
                        from: spans,
                        baseSize: tableFontSize,
                        baseBold: isHeader,
                        baseColor: isHeader ? Self.headingColor : Self.bodyTextColor
                    )
                    let line = CTLineCreateWithAttributedString(attr)
                    let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + cellPadX * 2 + 2
                    maxWidths[col] = max(maxWidths[col], min(width, geom.width * 0.65))
                }
            }
            let minColWidth = min(56, (geom.width / CGFloat(colCount)) * 0.55)
            let totalWanted = max(1, maxWidths.reduce(0, +))
            var colWidths = maxWidths.map { max(minColWidth, ($0 / totalWanted) * geom.width) }
            let sumScaled = colWidths.reduce(0, +)
            if sumScaled > 0 {
                let factor = geom.width / sumScaled
                colWidths = colWidths.map { $0 * factor }
            }

            func layoutRow(_ row: [[StyledSpan]], isHeader: Bool) -> (height: CGFloat, cells: [[MeasuredLine]]) {
                var cellLines: [[MeasuredLine]] = []
                var maxTextHeight: CGFloat = 0
                let baseFont = isHeader ? boldFont : regularFont
                for col in 0..<colCount {
                    let spans = col < row.count ? row[col] : []
                    let attr = makeAttributedString(
                        from: spans,
                        baseSize: tableFontSize,
                        baseBold: isHeader,
                        baseColor: isHeader ? Self.headingColor : Self.bodyTextColor
                    )
                    let textWidth = max(14, colWidths[col] - cellPadX * 2)
                    let wrapped = wrapLines(attr, width: textWidth, baseFont: baseFont, lineSpacing: 3)
                    let h = wrapped.reduce(0) { $0 + $1.lineHeight }
                    maxTextHeight = max(maxTextHeight, h)
                    cellLines.append(wrapped)
                }
                let rowHeight = max(20, maxTextHeight + cellPadY * 2)
                return (rowHeight, cellLines)
            }

            func drawRow(_ laidOut: (height: CGFloat, cells: [[MeasuredLine]]), fillColor: CGColor?, topY: CGFloat) {
                let ctx = writer.context
                let rowRect = CGRect(x: geom.textX, y: topY, width: geom.width, height: laidOut.height)
                if let fillColor {
                    ctx.saveGState()
                    ctx.setFillColor(fillColor)
                    ctx.fill(writer.pdfRect(rowRect))
                    ctx.restoreGState()
                }
                ctx.saveGState()
                ctx.setStrokeColor(Self.borderColor)
                ctx.setLineWidth(0.5)
                ctx.stroke(writer.pdfRect(rowRect))

                var colX = geom.textX
                for col in 0..<colCount {
                    let w = colWidths[col]
                    if col > 0 {
                        ctx.move(to: CGPoint(x: colX, y: writer.pdfY(topY)))
                        ctx.addLine(to: CGPoint(x: colX, y: writer.pdfY(topY + laidOut.height)))
                        ctx.strokePath()
                    }
                    let align = normalizedAlignments[col]
                    var lineY = topY + cellPadY
                    for line in laidOut.cells[col] {
                        let innerW = max(0, w - cellPadX * 2)
                        let lineX: CGFloat
                        switch align {
                        case .left:
                            lineX = colX + cellPadX
                        case .center:
                            lineX = colX + cellPadX + max(0, (innerW - line.width) / 2)
                        case .right:
                            lineX = colX + cellPadX + max(0, innerW - line.width)
                        }
                        drawMeasuredLine(line, x: lineX, topY: lineY)
                        lineY += line.lineHeight
                    }
                    colX += w
                }
                ctx.restoreGState()
            }

            let headerLaidOut = layoutRow(headerRow, isHeader: true)
            let firstBodyHeight = bodyRows.first.map { layoutRow($0, isHeader: false).height } ?? 0

            if writer.cursorY + headerLaidOut.height + min(firstBodyHeight, 32) > writer.maxY && writer.cursorY > writer.marginTop {
                writer.beginNewPage()
            }

            var pageSliceStartY = writer.cursorY
            drawRow(headerLaidOut, fillColor: Self.tableHeaderFillColor, topY: writer.cursorY)
            writer.advanceCursor(to: writer.cursorY + headerLaidOut.height)

            for (rowIdx, rawBodyRow) in bodyRows.enumerated() {
                let rowLayout = layoutRow(rawBodyRow, isHeader: false)
                if writer.cursorY + rowLayout.height > writer.maxY && writer.cursorY > writer.marginTop {
                    drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: pageSliceStartY, bottomY: writer.cursorY)
                    writer.beginNewPage()
                    pageSliceStartY = writer.cursorY
                    drawRow(headerLaidOut, fillColor: Self.tableHeaderFillColor, topY: writer.cursorY)
                    writer.advanceCursor(to: writer.cursorY + headerLaidOut.height)
                }
                let fill = rowIdx % 2 == 1 ? Self.tableStripeFillColor : nil
                drawRow(rowLayout, fillColor: fill, topY: writer.cursorY)
                writer.advanceCursor(to: writer.cursorY + rowLayout.height)
                try rowProgress?(rowIdx + 1, bodyRows.count)
            }

            drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: pageSliceStartY, bottomY: writer.cursorY)
            writer.addSpacing(9)
        }

        private func drawImage(url: URL, alt: String, quoteDepth: Int, listDepth: Int) {
            let geom = contentGeometry(quoteDepth: quoteDepth, listDepth: listDepth)
            if let localURL = Self.resolveLocalImageURL(url, relativeTo: sourceURL),
               let source = CGImageSourceCreateWithURL(localURL as CFURL, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1600,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                   cgImage.width > 0, cgImage.height > 0 {
                    let imgW = CGFloat(cgImage.width)
                    let imgH = CGFloat(cgImage.height)
                    let maxHeight: CGFloat = 360
                    let scale = min(1, min(geom.width / imgW, maxHeight / imgH))
                    let drawW = max(1, imgW * scale)
                    let drawH = max(1, imgH * scale)

                    if writer.cursorY + drawH > writer.maxY && writer.cursorY > writer.marginTop {
                        writer.beginNewPage()
                    }

                    let startY = writer.cursorY
                    let imageRect = CGRect(x: geom.textX, y: startY, width: drawW, height: drawH)
                    writer.context.saveGState()
                    writer.context.draw(cgImage, in: writer.pdfRect(imageRect))
                    writer.context.restoreGState()
                    writer.advanceCursor(to: startY + drawH)
                    drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: startY, bottomY: writer.cursorY)
                    writer.addSpacing(8)
                    return
                }
            }

            let fallbackText = "[Image: \(alt.isEmpty ? url.lastPathComponent : alt)]"
            drawParagraph(
                spans: [StyledSpan(text: fallbackText, isItalic: true)],
                quoteDepth: quoteDepth,
                listDepth: listDepth,
                marker: nil
            )
        }

        private static func resolveLocalImageURL(_ url: URL, relativeTo sourceURL: URL) -> URL? {
            if let scheme = url.scheme?.lowercased(), scheme != "file" {
                return nil
            }
            if url.isFileURL {
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
            let baseDir = sourceURL.deletingLastPathComponent()
            let relativePath = url.path.removingPercentEncoding ?? url.path
            let candidate = baseDir.appendingPathComponent(relativePath).standardizedFileURL
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }

        private func drawThematicBreak(quoteDepth: Int, listDepth: Int) {
            let geom = contentGeometry(quoteDepth: quoteDepth, listDepth: listDepth)
            if writer.cursorY + 20 > writer.maxY && writer.cursorY > writer.marginTop {
                writer.beginNewPage()
            }
            let startY = writer.cursorY
            let pdfLineY = writer.pdfY(startY + 10)
            writer.context.saveGState()
            writer.context.setStrokeColor(Self.borderColor)
            writer.context.setLineWidth(0.75)
            writer.context.move(to: CGPoint(x: geom.textX, y: pdfLineY))
            writer.context.addLine(to: CGPoint(x: geom.textX + geom.width, y: pdfLineY))
            writer.context.strokePath()
            writer.context.restoreGState()
            writer.advanceCursor(to: startY + 20)
            drawQuoteDecorationIfNeeded(quoteDepth: quoteDepth, quoteLeft: geom.quoteLeft, topY: startY, bottomY: writer.cursorY)
        }
    }
}
