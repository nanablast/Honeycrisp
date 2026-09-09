import Testing
import AVFoundation
import HoneycrispCore
@testable import Honeycrisp

@Suite(.serialized)
@MainActor struct TrimPlaybackTests {
    private func editor() async -> ToolModel {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("HoneycrispCoreTests/Fixtures/clip.mov")
        let model = ToolModel(tool: .trimVideo, origin: .init(urls: [source], screenPoint: .zero))
        await model.loadTask?.value
        model.player?.isMuted = true
        return model
    }

    @Test func handlesCannotCrossAndPreserveAtLeastOneFrame() async throws {
        let model = await editor()
        defer { model.close() }
        let playback = try #require(model.trimPlayback)
        model.setTrimEnd(0.6)
        model.setTrimStart(0.9)
        #expect(abs(model.trimStart - (0.6 - model.trimFrameInterval)) < 0.000001)
        model.setTrimEnd(-1)
        #expect(model.trimEnd > model.trimStart)
        #expect(abs(model.trimEnd - model.trimStart - model.trimFrameInterval) < 0.000001)
        model.setTrimStart(-2)
        #expect(model.trimStart == 0)
        model.setTrimEnd(100)
        #expect(model.trimEnd == model.duration)
        model.setTrimStart(.nan); model.setTrimEnd(.infinity)
        #expect(model.trimStart == 0 && model.trimEnd == model.duration)
        await playback.seekTask?.value
    }

    @Test func scrubbingIsBoundedAndResetReturnsToStart() async throws {
        let model = await editor()
        defer { model.close() }
        let playback = try #require(model.trimPlayback)
        model.setTrimStart(0.2); model.setTrimEnd(0.8)
        await playback.seekTask?.value
        let item = try #require(playback.player.currentItem)
        #expect(abs(item.reversePlaybackEndTime.seconds - 0.2) < 0.0001)
        #expect(abs(item.forwardPlaybackEndTime.seconds - 0.8) < 0.0001)
        #expect(playback.currentTime < 0.8 && playback.currentTime >= 0.2)

        playback.scrub(to: -10)
        await playback.seekTask?.value
        #expect(abs(playback.player.currentTime().seconds - 0.2) < 0.001)
        playback.scrub(to: 100)
        await playback.seekTask?.value
        #expect(playback.player.currentTime().seconds < 0.8)
        #expect(!playback.isPlaying)

        model.resetTrim()
        await playback.seekTask?.value
        #expect(model.trimStart == 0 && model.trimEnd == model.duration)
        #expect(abs(playback.player.currentTime().seconds) < 0.001)
    }

    @Test func playbackStopsAtEndAndReplaysOnlySelection() async throws {
        let model = await editor()
        defer { model.close() }
        let playback = try #require(model.trimPlayback)
        model.setTrimStart(0.2); model.setTrimEnd(0.6)
        playback.play()
        await playback.seekTask?.value
        #expect(playback.isPlaying)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while playback.isPlaying, ContinuousClock.now < deadline {
            let time = playback.player.currentTime().seconds
            #expect(time >= 0.199 && time <= 0.601)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!playback.isPlaying)
        #expect(playback.player.rate == 0)
        #expect(abs(playback.player.currentTime().seconds - 0.6) < 0.001)
        playback.play()
        await playback.seekTask?.value
        #expect(abs(playback.player.currentTime().seconds - 0.2) < 0.03)
        model.close()
        #expect(playback.player.rate == 0 && !playback.isPlaying)
    }
}
