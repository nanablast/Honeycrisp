import Testing
import Foundation
@testable import HoneycrispCore

struct FileSafetyTests {
    @Test func savingKeepsExistingFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Honeycrisp-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("photo.png")
        try Data("original".utf8).write(to: original)
        let destination = FileUtilities.uniqueURL(in: root, name: "photo.png")
        #expect(destination.lastPathComponent == "photo 2.png")
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
    }

    @Test func archivePathsCannotEscapeDestination() throws {
        for name in ["../../secret", "/tmp/escape", "dir/../escape", "dir\\..\\escape", "C:/escape"] {
            #expect(throws: ConversionError.self) { try ArchiveConverter.validateEntryNames([name]) }
        }
        try ArchiveConverter.validateEntryNames(["./photos/one.png", "notes.txt"])
    }

    @Test func pageSelectionRetainsRequestedOrder() throws {
        #expect(try FileUtilities.parsePages("3, 1-2, 3", pageCount: 4) == [2, 0, 1])
        #expect(throws: ConversionError.self) { try FileUtilities.parsePages("0, 1", pageCount: 4) }
        #expect(throws: ConversionError.self) { try FileUtilities.parsePages("2-7", pageCount: 4) }
        #expect(throws: ConversionError.self) { try FileUtilities.parsePages("2-1", pageCount: 4) }
    }
}
