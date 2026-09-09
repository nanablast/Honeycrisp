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
        let preset = request.options.codec == .hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ConversionError.unsupported("macOS cannot export this video's codec.")
        }
        let type: AVFileType = request.format == .mov ? .mov : .mp4
        guard session.supportedFileTypes.contains(type) else { throw ConversionError.unsupported("This video cannot be exported as \(request.format.label).") }
        let suffix = request.tool == .trimVideo ? "trimmed" : (request.tool == .cropVideo ? "cropped" : nil)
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
        session.shouldOptimizeForNetworkUse = false
        try await Self.export(session, to: output, type: type, progress: progress)
        return [output]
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

    private func croppedComposition(asset: AVAsset, crop: NormalizedCrop, duration: Double) async throws -> AVVideoComposition {
        guard crop.isValid else { throw ConversionError.invalidInput("The crop must stay inside the video.") }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ConversionError.invalidInput("This file has no video track.") }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: naturalSize).applying(transform)
        let width = max(2, floor(bounds.width * crop.width / 2) * 2)
        let height = max(2, floor(bounds.height * crop.height / 2) * 2)
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        let frameRate = try await track.load(.nominalFrameRate)
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, min(60, frameRate.rounded()))))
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
        guard duration <= 60 else { throw ConversionError.invalidInput("GIF export supports clips up to 60 seconds. Use Trim first for a longer video.") }
        let output = FileUtilities.outputURL(for: request.source, format: .gif, in: directory)
        let fps = max(1, min(24, request.options.gifFrameRate))
        let frameCount = max(1, Int(ceil(duration * Double(fps))))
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
            let time = CMTime(seconds: Double(frame) / Double(fps), preferredTimescale: 600)
            let result = try await generator.image(at: time)
            autoreleasepool { CGImageDestinationAddImage(destination, result.image, properties) }
            progress(Double(frame + 1) / Double(frameCount + 1))
        }
        guard CGImageDestinationFinalize(destination) else { throw ConversionError.failed("Could not finish the GIF. Try a shorter clip.") }
        progress(1)
        return [output]
    }
}
