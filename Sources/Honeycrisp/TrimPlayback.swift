import AVFoundation
import Combine

/// Keeps the preview and its playback controls inside the selected source range.
@MainActor final class TrimPlayback: ObservableObject {
    enum Boundary { case start, end }

    let player: AVPlayer
    let duration: Double
    let frameInterval: Double
    @Published private(set) var currentTime = 0.0
    @Published private(set) var isPlaying = false
    private(set) var start = 0.0
    private(set) var end: Double
    private(set) var seekTask: Task<Void, Never>?
    private var observations: PlaybackObservations?
    private var seekGeneration = 0
    private var isSeeking = false
    private var restartOnPlay = true
    private var closed = false

    init(asset: AVAsset, duration: Double, frameInterval: Double) {
        self.duration = duration
        self.end = duration
        self.frameInterval = min(duration, frameInterval)
        let item = AVPlayerItem(asset: asset)
        item.forwardPlaybackEndTime = Self.time(duration)
        item.reversePlaybackEndTime = .zero
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        let periodic = player.addPeriodicTimeObserver(forInterval: Self.time(1.0 / 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.observe(time.seconds) }
        }
        let ended = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishPlayback() }
        }
        observations = PlaybackObservations(player: player, periodic: periodic, ended: ended)
    }

    var selectedDuration: Double { end - start }
    var lastPreviewTime: Double { max(start, end - min(frameInterval, selectedDuration)) }

    func select(start: Double, end: Double, preview boundary: Boundary) {
        guard !closed, start.isFinite, end.isFinite, start >= 0, end > start, end <= duration else { return }
        self.start = start; self.end = end
        player.currentItem?.reversePlaybackEndTime = Self.time(start)
        player.currentItem?.forwardPlaybackEndTime = Self.time(end)
        restartOnPlay = true
        seek(to: boundary == .start ? start : lastPreviewTime)
    }

    func scrub(to seconds: Double) {
        guard !closed, seconds.isFinite else { return }
        restartOnPlay = false
        seek(to: min(max(seconds, start), lastPreviewTime))
    }

    func togglePlayback() {
        if isPlaying { pause() }
        else { play() }
    }

    func play() {
        guard !closed else { return }
        let target = restartOnPlay || currentTime >= lastPreviewTime ? start : currentTime
        restartOnPlay = false
        seek(to: target, resume: true)
    }

    func pause() {
        seekGeneration += 1
        seekTask?.cancel(); seekTask = nil
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        isPlaying = false
        isSeeking = false
    }

    func close() {
        closed = true
        pause()
        observations = nil
    }

    private func seek(to seconds: Double, resume: Bool = false) {
        seekTask?.cancel()
        seekGeneration += 1
        let generation = seekGeneration
        let target = min(max(seconds, start), lastPreviewTime)
        player.pause()
        isPlaying = resume
        isSeeking = true
        currentTime = target
        seekTask = Task { [weak self, player] in
            guard !Task.isCancelled else { return }
            let finished = await player.seek(to: Self.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
            guard let self, !self.closed, !Task.isCancelled, self.seekGeneration == generation else { return }
            self.isSeeking = false
            if finished && resume { player.play() }
            else { self.isPlaying = false }
        }
    }

    private func observe(_ seconds: Double) {
        guard !closed, !isSeeking, seconds.isFinite else { return }
        if seconds < start - 0.001 || seconds > end + 0.001 {
            seek(to: min(max(seconds, start), lastPreviewTime))
            return
        }
        currentTime = min(max(seconds, start), end)
    }

    private func finishPlayback() {
        guard !closed, !isSeeking else { return }
        // Ignore an end notification queued just before the selection changed.
        guard player.currentTime().seconds >= end - max(0.001, frameInterval / 2) else { return }
        player.pause()
        isPlaying = false
        currentTime = end
        restartOnPlay = true
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60_000) }
}

/// Immutable ownership of opaque framework tokens; also cleans up if a panel
/// disappears without the normal close action. Both removal APIs are thread-safe.
private final class PlaybackObservations: @unchecked Sendable {
    let player: AVPlayer
    let periodic: Any
    let ended: NSObjectProtocol
    init(player: AVPlayer, periodic: Any, ended: NSObjectProtocol) {
        self.player = player; self.periodic = periodic; self.ended = ended
    }
    deinit {
        player.removeTimeObserver(periodic)
        NotificationCenter.default.removeObserver(ended)
    }
}
