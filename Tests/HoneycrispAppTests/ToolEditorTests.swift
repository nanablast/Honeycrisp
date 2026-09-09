import Testing
import AppKit
import SwiftUI
import AVKit
import HoneycrispCore
@testable import Honeycrisp

@Suite(.serialized)
@MainActor struct ToolEditorTests {
    private var video: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("HoneycrispCoreTests/Fixtures/clip.mov")
    }

    @Test func trimPanelRendersPreviewAndSubmitsSelectedRange() async throws {
        _ = NSApplication.shared
        let model = ToolModel(tool: .trimVideo, origin: .init(urls: [video], screenPoint: .zero))
        defer { model.close() }
        await model.loadTask?.value
        #expect(!model.loading && !model.loadFailed)
        #expect(abs(model.duration - 1.25) < 0.01)
        let player = try #require(model.player)

        // Exercise the actual SwiftUI/AppKit view graph that previously aborted
        // while creating the video preview, before conversion even started.
        // Use the production panel configuration: a plain NSPanel missed the
        // background-dragging behavior that swallowed timeline gestures.
        let window = FloatingPanel(keyboard: true)
        window.setContentSize(CGSize(width: 354, height: 500))
        defer { window.close() }
        let host = NSHostingView(rootView: ToolEditorView(model: model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let preview = try #require(descendant(AVPlayerView.self, in: host))
        #expect(preview.player === player)
        #expect(preview.controlsStyle == .none)
        #expect(host.fittingSize.width == 354)
        #expect(host.fittingSize.height > 300)

        #expect(!window.isMovableByWindowBackground)
        #expect(window.isMovable)
        let dragRegion = try #require(descendant(WindowDragView.self, in: host))
        let dragBounds = dragRegion.convert(dragRegion.bounds, to: host)
        let previewBounds = preview.convert(preview.bounds, to: host)
        #expect(dragBounds.width > 100 && dragBounds.height > 20)
        #expect(dragBounds.maxY <= previewBounds.minY)
        #expect(dragBounds.minX > 42) // Clear of the close button at x = 16...42.
        let titlePoint = dragRegion.convert(CGPoint(x: dragRegion.bounds.midX, y: dragRegion.bounds.midY), to: host.superview)
        #expect(host.hitTest(titlePoint) === dragRegion)
        let closePoint = host.convert(CGPoint(x: 29, y: dragBounds.midY), to: host.superview)
        let closeTarget = try #require(host.hitTest(closePoint))
        #expect(closeTarget !== dragRegion)

        var submitted: ConversionRequest?
        model.apply = { submitted = $0 }
        model.setTrimStart(0.2); model.setTrimEnd(0.8)
        model.submit()
        let request = try #require(submitted)
        #expect(request.tool == .trimVideo)
        #expect(request.options.trimStart == 0.2 && request.options.trimEnd == 0.8)
        #expect(request.source == video)
        model.close()
        #expect(player.rate == 0)
    }

    @Test func unreadableVideoReportsErrorWithoutSubmitting() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("Honeycrisp-invalid-\(UUID().uuidString).mov")
        try Data("not a video".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = ToolModel(tool: .trimVideo, origin: .init(urls: [source], screenPoint: .zero))
        defer { model.close() }
        await model.loadTask?.value
        #expect(!model.loading && model.loadFailed)
        #expect(model.error != nil && model.player == nil)
        var submitted = false
        model.apply = { _ in submitted = true }
        model.submit()
        #expect(!submitted)
    }

    @Test func invalidTrimValuesDoNotCrashOrSubmit() async throws {
        let model = ToolModel(tool: .trimVideo, origin: .init(urls: [video], screenPoint: .zero))
        defer { model.close() }
        await model.loadTask?.value
        var submitted = false
        model.apply = { _ in submitted = true }
        for value in [Double.nan, .infinity, -.infinity, -1, 2] {
            model.trimStart = value
            model.submit()
            #expect(!submitted && model.error != nil)
        }
        #expect(ToolEditorView.time(.nan) == "—")
        #expect(ToolEditorView.time(.infinity) == "—")
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let found = descendant(type, in: child) { return found } }
        return nil
    }
}
