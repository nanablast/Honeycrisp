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

    @Test func trimVideoToGIFAndTrimAudioSubmitProperRequests() async throws {
        _ = NSApplication.shared
        let videoModel = ToolModel(tool: .trimVideo, origin: .init(urls: [video], screenPoint: .zero))
        defer { videoModel.close() }
        await videoModel.loadTask?.value
        var videoRequest: ConversionRequest?
        videoModel.apply = { videoRequest = $0 }
        videoModel.trimOutputFormat = .gif
        videoModel.gifFrameRate = 10
        videoModel.setTrimStart(0.1)
        videoModel.setTrimEnd(0.6)
        videoModel.submit()
        let gifReq = try #require(videoRequest)
        #expect(gifReq.format == .gif)
        #expect(gifReq.tool == .trimVideo)
        #expect(gifReq.options.gifFrameRate == 10)

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Honeycrisp-audio-tool-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let frames = 4410
        var wavData = Data()
        func ascii(_ s: String) { wavData.append(Data(s.utf8)) }
        func u32(_ v: UInt32) { var l = v.littleEndian; withUnsafeBytes(of: &l) { wavData.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var l = v.littleEndian; withUnsafeBytes(of: &l) { wavData.append(contentsOf: $0) } }
        ascii("RIFF"); u32(UInt32(36 + frames * 2)); ascii("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(44100); u32(88200); u16(2); u16(16); ascii("data"); u32(UInt32(frames * 2))
        wavData.append(Data(repeating: 0, count: frames * 2))
        try wavData.write(to: wavURL)

        let audioModel = ToolModel(tool: .trimAudio, origin: .init(urls: [wavURL], screenPoint: .zero))
        defer { audioModel.close() }
        await audioModel.loadTask?.value
        #expect(!audioModel.loading && !audioModel.loadFailed)
        #expect(audioModel.duration > 0.08)

        var audioRequest: ConversionRequest?
        audioModel.apply = { audioRequest = $0 }
        audioModel.submit()
        let trimAudioReq = try #require(audioRequest)
        #expect(trimAudioReq.tool == .trimAudio)
        #expect(trimAudioReq.format == .wav)
    }

    @Test func compressPanelLoadsSourceFrameRateAndSubmitsVideoFrameRate() async throws {
        _ = NSApplication.shared
        let model = ToolModel(tool: .compressVideo, origin: .init(urls: [video], screenPoint: .zero))
        defer { model.close() }
        await model.loadTask?.value
        #expect(!model.loading && !model.loadFailed)
        #expect(model.videoFrameRate == .original)
        let fps = try #require(model.sourceFrameRate)
        #expect(fps > 1 && fps < 121)
        #expect(model.videoSourceSummary.contains("fps"))

        var submitted: ConversionRequest?
        model.apply = { submitted = $0 }
        model.videoFrameRate = .fps30
        model.submit()
        let request = try #require(submitted)
        #expect(request.tool == .compressVideo)
        #expect(request.options.videoFrameRate == .fps30)
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let found = descendant(type, in: child) { return found } }
        return nil
    }
}
