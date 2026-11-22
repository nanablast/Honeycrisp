import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// AVAssetExportSession explicitly supports progress reads and cancellation while exporting.
private final class ExportHandle: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}

public struct VideoConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let asset = AVURLAsset(url: request.source)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw ConversionError.invalidInput("The video has no playable duration.") }
        if request.format == .gif { return try await makeGIF(request, asset: asset, duration: duration, directory: directory, progress: progress) }
        guard [.mp4, .mov].contains(request.format) else { throw ConversionError.unsupported("Choose MP4, MOV, or GIF for this video.") }
        let preset = Self.selectExportPreset(
            for: asset,
            tool: request.tool,
            codec: request.options.codec,
            resolution: request.options.videoResolution
        )
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ConversionError.unsupported("macOS cannot export this video's codec.")
        }
        let type: AVFileType = request.format == .mov ? .mov : .mp4
        guard session.supportedFileTypes.contains(type) else { throw ConversionError.unsupported("This video cannot be exported as \(request.format.label).") }
        let suffix: String?
        switch request.tool {
        case .trimVideo: suffix = "trimmed"
        case .cropVideo: suffix = "cropped"
        case .compressVideo: suffix = "compressed"
        default: suffix = nil
        }
        let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory, suffix: suffix)
        if request.tool == .trimVideo {
            let start = request.options.trimStart, end = request.options.trimEnd ?? duration
            guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.05 else {
                throw ConversionError.invalidInput("Choose a start before the end, inside the video's duration.")
            }
            session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: min(duration, end), preferredTimescale: 600))
        }
        if let crop = request.options.crop {
            session.videoComposition = try await croppedComposition(asset: asset, crop: crop, duration: duration)
        }
        session.shouldOptimizeForNetworkUse = request.tool == .compressVideo
        try await Self.export(session, to: output, type: type, progress: progress)
        return [output]
    }

    private static func selectExportPreset(
        for asset: AVAsset,
        tool: FileTool?,
        codec: VideoCodec,
        resolution: VideoResolution
    ) -> String {
        let candidates: [String]
        switch resolution {
        case .p720:
            candidates = [AVAssetExportPreset1280x720, AVAssetExportPresetMediumQuality, AVAssetExportPresetHighestQuality]
        case .p1080:
            candidates = codec == .hevc
                ? [AVAssetExportPresetHEVC1920x1080, AVAssetExportPreset1920x1080, AVAssetExportPresetHighestQuality]
                : [AVAssetExportPreset1920x1080, AVAssetExportPresetHighestQuality]
        case .original:
            if tool == .compressVideo {
                candidates = codec == .hevc
                    ? [AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetMediumQuality, AVAssetExportPresetHighestQuality]
                    : [AVAssetExportPresetMediumQuality, AVAssetExportPresetHighestQuality]
            } else {
                candidates = codec == .hevc
                    ? [AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetHighestQuality]
                    : [AVAssetExportPresetHighestQuality]
            }
        }
        for candidate in candidates where AVAssetExportSession(asset: asset, presetName: candidate) != nil {
            return candidate
        }
        return AVAssetExportPresetHighestQuality
    }

    static func export(_ session: AVAssetExportSession, to output: URL, type: AVFileType, progress: @escaping ConversionProgress) async throws {
        let handle = ExportHandle(session)
        let observer = Task {
            while !Task.isCancelled {
                progress(Double(handle.session.progress))
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        defer { observer.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await handle.session.export(to: output, as: type)
        } onCancel: {
            handle.session.cancelExport()
        }
        progress(1)
    }

    static func resolvedFrameDuration(nominalFrameRate: Float, minFrameDuration: CMTime) -> CMTime {
        let candidateFPS: Double
        if nominalFrameRate.isFinite && nominalFrameRate > 0 {
            candidateFPS = Double(nominalFrameRate)
        } else if minFrameDuration.isValid && !minFrameDuration.isIndefinite
                    && minFrameDuration.seconds.isFinite && minFrameDuration.seconds > 0 {
            candidateFPS = 1.0 / minFrameDuration.seconds
        } else {
            candidateFPS = 30.0
        }
        let clampedFPS = max(1, min(120, Int(candidateFPS.rounded())))
        return CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
    }

    private func croppedComposition(asset: AVAsset, crop: NormalizedCrop, duration: Double) async throws -> AVVideoComposition {
        guard crop.isValid else { throw ConversionError.invalidInput("The crop must stay inside the video.") }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ConversionError.invalidInput("This file has no video track.") }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: naturalSize).applying(transform).standardized
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw ConversionError.invalidInput("This video's dimensions could not be read.")
        }
        let width = max(2, floor(bounds.width * crop.width / 2) * 2)
        let height = max(2, floor(bounds.height * crop.height / 2) * 2)
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        let frameRate = try await track.load(.nominalFrameRate)
        let minFrameDuration = (try? await track.load(.minFrameDuration)) ?? .invalid
        composition.frameDuration = Self.resolvedFrameDuration(nominalFrameRate: frameRate, minFrameDuration: minFrameDuration)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let adjusted = transform.concatenating(CGAffineTransform(translationX: -bounds.minX - bounds.width * crop.x, y: -bounds.minY - bounds.height * crop.y))
        layer.setTransform(adjusted, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        return composition
    }

    private func makeGIF(_ request: ConversionRequest, asset: AVAsset, duration: Double, directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let start = request.options.trimStart
        let end = request.options.trimEnd ?? duration
        guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.05 else {
            throw ConversionError.invalidInput("Choose a start before the end, inside the video's duration.")
        }
        let clipEnd = min(duration, end)
        let clipDuration = clipEnd - start
        guard clipDuration <= 60 else { throw ConversionError.invalidInput("GIF export supports clips up to 60 seconds. Use Trim first for a longer video.") }
        let gifSuffix = request.tool == .trimVideo ? "trimmed" : nil
        let output = FileUtilities.outputURL(for: request.source, format: .gif, in: directory, suffix: gifSuffix)
        let fps = max(1, min(24, request.options.gifFrameRate))
        let frameCount = max(1, Int(ceil(clipDuration * Double(fps))))
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else {
            throw ConversionError.failed("Could not create the GIF file.")
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let dimension = max(64, min(1440, request.options.gifMaxDimension))
        generator.maximumSize = CGSize(width: dimension, height: dimension)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: Int32(fps * 2))
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps), kCGImagePropertyGIFUnclampedDelayTime: 1.0 / Double(fps)]] as CFDictionary
        for frame in 0..<frameCount {
            try Task.checkCancellation()
            let rawSeconds = start + Double(frame) / Double(fps)
            let clampedSeconds = min(rawSeconds, max(start, clipEnd - 0.001))
            let time = CMTime(seconds: clampedSeconds, preferredTimescale: 600)
            let result = try await generator.image(at: time)
            autoreleasepool { CGImageDestinationAddImage(destination, result.image, properties) }
            progress(Double(frame + 1) / Double(frameCount + 1))
        }
        guard CGImageDestinationFinalize(destination) else { throw ConversionError.failed("Could not finish the GIF. Try a shorter clip.") }
        progress(1)
        return [output]
    }
}
