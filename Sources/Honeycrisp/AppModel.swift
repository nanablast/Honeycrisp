import AppKit
import SwiftUI
import HoneycrispCore

struct ConversionOrigin {
    var urls: [URL]
    var screenPoint: CGPoint
}

@MainActor final class JobModel: ObservableObject {
    enum State { case running, saving, complete, failed, cancelled, needsSave }
    let id = UUID()
    @Published var title: String
    @Published var detail: String
    @Published var progress: Double = 0
    @Published var state: State = .running
    @Published var outputs: [URL] = []
    var cancel: (() -> Void)?
    var dismiss: (() -> Void)?
    var show: (() -> Void)?
    var isWorking: Bool { state == .running || state == .saving }
    init(title: String, detail: String) { self.title = title; self.detail = detail }
}

struct RecentConversion: Identifiable, Sendable {
    let id: UUID
    let sourceName: String
    let outputs: [URL]
    var completed = Date()
}

@MainActor final class AppModel: ObservableObject {
    @Published var busy = false
    @Published var paused = false
    @Published private(set) var recent: [RecentConversion] = []
    let service = ConversionService()
    let sessionDirectory: URL
    var showJob: ((JobModel, CGPoint) -> Void)?
    var conversionCompleted: ((RecentConversion) -> Void)?
    var historyChanged: (() -> Void)?
    private let writer = ResultWriter()
    private var task: Task<Void, Never>?

    private struct PendingConversion {
        let job: JobModel
        let sourceName: String
        let directory: URL
        var remaining: [URL]
    }
    private var pending: [PendingConversion] = []

    init() {
        sessionDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("Honeycrisp-\(UUID().uuidString)", isDirectory: true)
    }

    var unsavedCount: Int { pending.reduce(0) { $0 + $1.remaining.count } }

    @discardableResult
    func convert(_ request: ConversionRequest, origin: ConversionOrigin) -> Task<Void, Never>? {
        guard !busy, let source = request.sources.first else { return nil }
        busy = true
        let sourceLabel = request.sources.count > 1
            ? "\(source.lastPathComponent) + \(request.sources.count - 1) more"
            : source.lastPathComponent
        let title = request.tool.map { $0.title } ?? (request.format == .extract ? "Extracting archive" : "Converting to \(request.format.label)")
        let job = JobModel(title: title, detail: sourceLabel)
        let directory = sessionDirectory.appendingPathComponent(job.id.uuidString, isDirectory: true)
        let destinationFolder: URL
        if source.path.hasPrefix(sessionDirectory.path) {
            destinationFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? source.deletingLastPathComponent()
        } else {
            destinationFolder = source.deletingLastPathComponent()
        }
        let isClipboardSource = source.path.hasPrefix(sessionDirectory.path)
        let clipboardTempFile = source
        job.cancel = { [weak self] in self?.task?.cancel() }
        showJob?(job, origin.screenPoint)
        historyChanged?()

        let conversion = Task { [weak self, job] in
            guard let self else { return }
            var keepDirectory = false
            do {
                let results = try await self.service.convert(request, in: directory) { [weak job] value in
                    Task { @MainActor in
                        if job?.state == .running { job?.progress = max(job?.progress ?? 0, min(1, value)) }
                    }
                }
                try Task.checkCancellation()
                job.state = .saving
                job.title = isClipboardSource ? "Saving to Downloads" : "Saving beside your original"
                job.cancel = nil
                let delivery = await self.writer.saveCopies(of: results, to: destinationFolder)
                job.outputs = delivery.saved.map(\.destination)
                if delivery.remaining.isEmpty {
                    self.complete(job, sourceName: sourceLabel)
                } else {
                    keepDirectory = true
                    self.pending.append(PendingConversion(job: job, sourceName: sourceLabel, directory: directory, remaining: delivery.remaining))
                    self.needsSave(job, count: delivery.remaining.count, error: delivery.errorDescription)
                }
            } catch {
                if error is CancellationError || Task.isCancelled {
                    job.state = .cancelled
                    job.dismiss?()
                } else {
                    job.state = .failed
                    job.title = "Could not convert this file"
                    job.detail = error.localizedDescription
                }
            }
            if !keepDirectory {
                await self.writer.removeTemporaryDirectory(directory)
                if isClipboardSource {
                    try? FileManager.default.removeItem(at: clipboardTempFile)
                }
            }
            self.busy = false
            self.task = nil
            self.historyChanged?()
        }
        task = conversion
        return conversion
    }

    private func complete(_ job: JobModel, sourceName: String) {
        job.progress = 1
        job.state = .complete
        job.cancel = nil
        job.show = nil
        job.dismiss?()
        let record = RecentConversion(id: job.id, sourceName: sourceName, outputs: job.outputs)
        recent.insert(record, at: 0)
        recent = Array(recent.prefix(8))
        historyChanged?()
        conversionCompleted?(record)
    }

    private func needsSave(_ job: JobModel, count: Int, error: String?) {
        job.title = "Choose where to save"
        job.detail = "\(count) converted file\(count == 1 ? "" : "s") need a writable folder."
        if let error { job.detail += "\n" + error }
        job.cancel = nil
        job.show = { [weak self] in Task { await self?.saveAllResults() } }
        job.state = .needsSave
    }

    @discardableResult
    func saveAllResults() async -> Bool {
        guard !pending.isEmpty else { return true }
        guard !busy else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.title = "Save converted files"; panel.prompt = "Save Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return false }
        return await savePendingResults(in: folder)
    }

    @discardableResult
    func savePendingResults(in folder: URL) async -> Bool {
        guard !busy else { return false }
        busy = true
        historyChanged?()
        var firstFailure: JobModel?
        for id in pending.map({ $0.job.id }) {
            guard let index = pending.firstIndex(where: { $0.job.id == id }) else { continue }
            let item = pending[index]
            item.job.title = "Saving converted files"
            item.job.state = .saving
            showJob?(item.job, NSEvent.mouseLocation)
            let delivery = await writer.saveCopies(of: item.remaining, to: folder)
            item.job.outputs.append(contentsOf: delivery.saved.map(\.destination))
            // Remove each saved source immediately. A later retry must not duplicate it.
            pending[index].remaining = delivery.remaining
            if delivery.remaining.isEmpty {
                pending.remove(at: index)
                complete(item.job, sourceName: item.sourceName)
                await writer.removeTemporaryDirectory(item.directory)
            } else {
                needsSave(item.job, count: delivery.remaining.count, error: delivery.errorDescription)
                if firstFailure == nil { firstFailure = item.job }
            }
        }
        busy = false
        historyChanged?()
        if let firstFailure { showJob?(firstFailure, NSEvent.mouseLocation) }
        return pending.isEmpty
    }

    func shutdown() {
        task?.cancel()
        try? FileManager.default.removeItem(at: sessionDirectory)
    }
}
