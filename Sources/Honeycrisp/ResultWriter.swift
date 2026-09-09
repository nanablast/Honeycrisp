import Foundation
import HoneycrispCore

struct SavedCopy: Sendable {
    let source: URL
    let destination: URL
}

struct ResultDelivery: Sendable {
    var saved: [SavedCopy] = []
    var remaining: [URL] = []
    var errorDescription: String?
}

/// Large files and PDF batches are copied away from the UI thread.
actor ResultWriter {
    func saveCopies(of sources: [URL], to directory: URL) -> ResultDelivery {
        var result = ResultDelivery()
        for source in sources {
            do {
                let destination = try FileUtilities.saveCopy(of: source, to: directory)
                result.saved.append(SavedCopy(source: source, destination: destination))
            } catch {
                result.remaining.append(source)
                if result.errorDescription == nil { result.errorDescription = error.localizedDescription }
            }
        }
        return result
    }

    func removeTemporaryDirectory(_ directory: URL) { try? FileManager.default.removeItem(at: directory) }
}
