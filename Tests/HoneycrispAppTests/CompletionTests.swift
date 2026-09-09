import Testing
import Foundation
import UserNotifications
import HoneycrispCore
@testable import Honeycrisp

@Suite(.serialized)
@MainActor struct CompletionTests {
    @Test func successDismissesProgressAndReportsSavedFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("notes.txt")
        try Data("Keep the original".utf8).write(to: source)
        let model = AppModel()
        defer { model.shutdown() }
        var dismissed = 0
        var job: JobModel?
        var completed: RecentConversion?
        model.showJob = { current, _ in
            job = current
            current.dismiss = { dismissed += 1 }
        }
        model.conversionCompleted = { record in
            #expect(record.outputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            completed = record
        }
        let task = try #require(model.convert(.init(source: source, format: .gzip), origin: .init(urls: [source], screenPoint: .zero)))
        await task.value
        let record = try #require(completed)
        #expect(!model.busy && job?.state == .complete)
        #expect(dismissed == 1 && model.unsavedCount == 0)
        #expect(record.outputs.count == 1 && record.outputs[0].deletingLastPathComponent() == root)
        #expect(model.recent.first?.id == record.id)
        #expect(try String(contentsOf: source, encoding: .utf8) == "Keep the original")
    }

    @Test func failedConversionDoesNotAnnounceSuccess() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("broken.png")
        try Data("not an image".utf8).write(to: source)
        let model = AppModel()
        defer { model.shutdown() }
        var job: JobModel?
        var completed = false
        model.showJob = { current, _ in job = current }
        model.conversionCompleted = { _ in completed = true }
        let task = try #require(model.convert(.init(source: source, format: .jpg), origin: .init(urls: [source], screenPoint: .zero)))
        await task.value
        #expect(job?.state == .failed && !completed)
        #expect(!model.busy && model.recent.isEmpty)
    }

    @Test func partialSaveRetriesOnlyRemainingFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("saved", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        let writer = ResultWriter()
        let partial = await writer.saveCopies(of: [first, second], to: destination)
        #expect(partial.saved.map(\.source) == [first])
        #expect(partial.remaining == [second])
        try Data("second".utf8).write(to: second)
        let retry = await writer.saveCopies(of: partial.remaining, to: destination)
        #expect(retry.remaining.isEmpty && retry.saved.map(\.source) == [second])
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted()
        #expect(names == ["first.txt", "second.txt"])
    }

    @Test func notificationIsSilentAndCanRevealAllOutputs() {
        let outputs = [URL(fileURLWithPath: "/tmp/page-1.pdf"), URL(fileURLWithPath: "/tmp/page-2.pdf")]
        let record = RecentConversion(id: UUID(), sourceName: "document.pdf", outputs: outputs)
        let content = CompletionNotifications.content(for: record)
        #expect(content.title == "Conversion complete")
        #expect(content.body == "Saved 2 files from document.pdf.")
        #expect(content.sound == nil && content.badge == nil)
        #expect(content.userInfo["outputPaths"] as? [String] == outputs.map(\.path))
        #expect(!content.categoryIdentifier.isEmpty)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Honeycrisp-completion-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
