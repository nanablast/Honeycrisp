import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

// AVAssetExportSession explicitly supports progress reads and cancellation while exporting.
private final class ExportHandle: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class WriterSessionBox: @unchecked Sendable {
    let reader: AVAssetReader
    let writer: AVAssetWriter
    init(reader: AVAssetReader, writer: AVAssetWriter) {
        self.reader = reader
        self.writer = writer
    }
    func cancel() {
        reader.cancelReading()
        writer.cancelWriting()
    }
}

private final class StreamPumpBox: @unchecked Sendable {
    let output: AVAssetReaderOutput
    let input: AVAssetWriterInput
    var pendingSample: CMSampleBuffer?
    init(output: AVAssetReaderOutput, input: AVAssetWriterInput, pendingSample: CMSampleBuffer? = nil) {
        self.output = output
        self.input = input
        self.pendingSample = pendingSample
    }
}

public struct VideoConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let asset = AVURLAsset(url: request.source)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw ConversionError.invalidInput("The video has no playable duration.") }
        if request.format == .gif { return try await makeGIF(request, asset: asset, duration: duration, directory: directory, progress: progress) }
        guard [.mp4, .mov].contains(request.format) else { throw ConversionError.unsupported("Choose MP4, MOV, or GIF for this video.") }

        let type: AVFileType = request.format == .mov ? .mov : .mp4
        let suffix: String?
        switch request.tool {
        case .trimVideo: suffix = "trimmed"
        case .cropVideo: suffix = "cropped"
        case .compressVideo: suffix = "compressed"
        default: suffix = nil
        }
        let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory, suffix: suffix)

        var trimRange: CMTimeRange?
        if request.tool == .trimVideo {
            let start = request.options.trimStart, end = request.options.trimEnd ?? duration
            guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.05 else {
                throw ConversionError.invalidInput("Choose a start before the end, inside the video's duration.")
            }
            trimRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: min(duration, end), preferredTimescale: 600)
            )
        }

        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ConversionError.invalidInput("This file has no video track.")
        }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []

        if await canUsePassthrough(
            asset: asset,
            videoTrack: videoTrack,
            audioTracks: audioTracks,
            request: request,
            fileType: type
        ), let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
           session.supportedFileTypes.contains(type) {
            if let trimRange {
                session.timeRange = trimRange
            }
            session.shouldOptimizeForNetworkUse = true
            do {
                try await Self.export(session, to: output, type: type, progress: progress)
                return [output]
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: output)
                throw CancellationError()
            } catch {
                // Fall back to full-FPS reader/writer transcoding if container passthrough fails.
                try? FileManager.default.removeItem(at: output)
            }
        }

        try await transcodeWithAssetWriter(
            asset: asset,
            videoTrack: videoTrack,
            audioTrack: audioTracks.first,
            duration: duration,
            trimRange: trimRange,
            request: request,
            fileType: type,
            output: output,
            progress: progress
        )
        return [output]
    }

    private func canUsePassthrough(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        audioTracks: [AVAssetTrack],
        request: ConversionRequest,
        fileType: AVFileType
    ) async -> Bool {
        guard request.options.crop == nil,
              request.tool != .compressVideo,
              request.options.videoResolution == .original,
              request.options.videoFrameRate == .original else {
            return false
        }

        let videoDescriptions = (try? await videoTrack.load(.formatDescriptions)) ?? []
        guard let firstVideoDesc = videoDescriptions.first else { return false }
        let videoSubType = CMFormatDescriptionGetMediaSubType(firstVideoDesc)
        let expectedVideoSubType: FourCharCode = request.options.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        guard videoSubType == expectedVideoSubType else { return false }

        if fileType == .mp4 {
            let compatibleAudioSubTypes: Set<FourCharCode> = [
                kAudioFormatMPEG4AAC,
                kAudioFormatMPEGLayer3,
                kAudioFormatAppleLossless,
                kAudioFormatMPEG4AAC_HE,
                kAudioFormatMPEG4AAC_HE_V2,
                kAudioFormatMPEG4AAC_LD,
                kAudioFormatMPEG4AAC_ELD,
                kAudioFormatMPEG4AAC_ELD_SBR,
                kAudioFormatMPEG4AAC_Spatial
            ]
            for audioTrack in audioTracks {
                let descs = (try? await audioTrack.load(.formatDescriptions)) ?? []
                guard let desc = descs.first else { return false }
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                guard compatibleAudioSubTypes.contains(subType) else { return false }
            }
        }

        guard let probe = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }
        return probe.supportedFileTypes.contains(fileType)
    }

    private func transcodeWithAssetWriter(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        audioTrack: AVAssetTrack?,
        duration: Double,
        trimRange: CMTimeRange?,
        request: ConversionRequest,
        fileType: AVFileType,
        output: URL,
        progress: @escaping ConversionProgress
    ) async throws {
        try? FileManager.default.removeItem(at: output)

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let uprightBounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform).standardized
        guard uprightBounds.width.isFinite, uprightBounds.height.isFinite,
              uprightBounds.width > 0, uprightBounds.height > 0,
              naturalSize.width.isFinite, naturalSize.height.isFinite,
              naturalSize.width > 0, naturalSize.height > 0 else {
            throw ConversionError.invalidInput("This video's dimensions could not be read.")
        }

        if let crop = request.options.crop {
            guard crop.isValid else { throw ConversionError.invalidInput("The crop must stay inside the video.") }
        }
        let effectiveCrop = request.options.crop ?? NormalizedCrop()
        let croppedDisplayWidth = uprightBounds.width * effectiveCrop.width
        let croppedDisplayHeight = uprightBounds.height * effectiveCrop.height

        let maxLongEdge: Double
        let maxShortEdge: Double
        switch request.options.videoResolution {
        case .original:
            maxLongEdge = .greatestFiniteMagnitude
            maxShortEdge = .greatestFiniteMagnitude
        case .p1080:
            maxLongEdge = 1920
            maxShortEdge = 1080
        case .p720:
            maxLongEdge = 1280
            maxShortEdge = 720
        }
        let longEdge = max(croppedDisplayWidth, croppedDisplayHeight)
        let shortEdge = min(croppedDisplayWidth, croppedDisplayHeight)
        let downscaleFactor = min(1.0, min(maxLongEdge / longEdge, maxShortEdge / shortEdge))
        let needsDownscale = downscaleFactor < 0.999

        let targetDisplayWidth = Self.evenDimension(croppedDisplayWidth * downscaleFactor)
        let targetDisplayHeight = Self.evenDimension(croppedDisplayHeight * downscaleFactor)

        let nominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
        let minFrameDuration = (try? await videoTrack.load(.minFrameDuration)) ?? .invalid
        let rawSourceFPS: Double
        if nominalFPS.isFinite && nominalFPS > 0 {
            rawSourceFPS = nominalFPS
        } else if minFrameDuration.isValid && !minFrameDuration.isIndefinite
                    && minFrameDuration.seconds.isFinite && minFrameDuration.seconds > 0 {
            rawSourceFPS = 1.0 / minFrameDuration.seconds
        } else {
            rawSourceFPS = 30.0
        }
        let safeSourceFPS = max(1.0, min(240.0, rawSourceFPS))
        let targetFPS = Self.resolvedTargetFrameRate(sourceFPS: safeSourceFPS, requested: request.options.videoFrameRate)
        let needsFrameRateReduction = targetFPS < (safeSourceFPS - 0.5)

        let usesVideoComposition = (request.options.crop != nil) || needsDownscale || needsFrameRateReduction

        let formatDescriptions = (try? await videoTrack.load(.formatDescriptions)) ?? []
        let firstDesc = formatDescriptions.first
        let colorInfo = Self.extractColorInfo(from: firstDesc)
        let useHDR10 = colorInfo.isHDR && request.options.codec == .hevc

        let sourcePixelFormat: OSType = useHDR10
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let reader = try AVAssetReader(asset: asset)
        if let trimRange {
            reader.timeRange = trimRange
        }

        let readerVideoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(sourcePixelFormat)
        ]

        let videoOutput: AVAssetReaderOutput
        let encodeWidth: Int
        let encodeHeight: Int
        let writerTransform: CGAffineTransform

        if usesVideoComposition {
            let composition = AVMutableVideoComposition()
            composition.renderSize = CGSize(width: targetDisplayWidth, height: targetDisplayHeight)
            composition.frameDuration = Self.frameDuration(forFPS: targetFPS)

            let trackDuration = (try? await videoTrack.load(.timeRange).end.seconds) ?? duration
            let safeCompEnd = max(duration, trackDuration) + 1.0
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: safeCompEnd, preferredTimescale: 600))

            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            let cropOriginX = uprightBounds.width * effectiveCrop.x
            let cropOriginY = uprightBounds.height * effectiveCrop.y
            let scaleX = CGFloat(targetDisplayWidth) / croppedDisplayWidth
            let scaleY = CGFloat(targetDisplayHeight) / croppedDisplayHeight
            var transform = preferredTransform
            transform = transform.concatenating(
                CGAffineTransform(translationX: -uprightBounds.minX - cropOriginX, y: -uprightBounds.minY - cropOriginY)
            )
            transform = transform.concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
            layer.setTransform(transform, at: .zero)
            instruction.layerInstructions = [layer]
            composition.instructions = [instruction]

            let compOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: readerVideoSettings)
            compOutput.videoComposition = composition
            compOutput.alwaysCopiesSampleData = false
            videoOutput = compOutput
            encodeWidth = targetDisplayWidth
            encodeHeight = targetDisplayHeight
            writerTransform = .identity
        } else {
            let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: readerVideoSettings)
            trackOutput.alwaysCopiesSampleData = false
            videoOutput = trackOutput
            encodeWidth = Self.evenDimension(naturalSize.width)
            encodeHeight = Self.evenDimension(naturalSize.height)
            writerTransform = preferredTransform
        }

        guard reader.canAdd(videoOutput) else {
            throw ConversionError.unsupported("macOS could not read this video's frames.")
        }
        reader.add(videoOutput)

        let estimatedSourceBitRate = Double((try? await videoTrack.load(.estimatedDataRate)) ?? 0)
        let averageBitRate = Self.computeTargetBitRate(
            width: encodeWidth,
            height: encodeHeight,
            fps: targetFPS,
            codec: request.options.codec,
            isCompress: request.tool == .compressVideo,
            sourceEstimatedBitRate: estimatedSourceBitRate,
            downscaled: needsDownscale,
            fpsReduced: needsFrameRateReduction,
            sourceFPS: safeSourceFPS
        )

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: averageBitRate,
            AVVideoExpectedSourceFrameRateKey: targetFPS,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int((targetFPS * 2.0).rounded()))
        ]
        if useHDR10 {
            compressionProps[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = true

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: request.options.codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: encodeWidth,
            AVVideoHeightKey: encodeHeight,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        if let colorProperties = colorInfo.writerProperties, (useHDR10 || !colorInfo.isHDR) {
            var candidateSettings = videoSettings
            candidateSettings[AVVideoColorPropertiesKey] = colorProperties
            if writer.canApply(outputSettings: candidateSettings, forMediaType: .video) {
                videoSettings = candidateSettings
            }
        }

        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw ConversionError.unsupported("macOS cannot encode this video with the selected settings.")
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = writerTransform
        guard writer.canAdd(videoInput) else {
            throw ConversionError.unsupported("Could not configure video encoder.")
        }
        writer.add(videoInput)

        var audioPump: StreamPumpBox?
        if let audioTrack {
            let audioDescs = (try? await audioTrack.load(.formatDescriptions)) ?? []
            let basicDesc = audioDescs.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            let rawSampleRate = basicDesc?.mSampleRate ?? 44_100
            let sampleRate = (rawSampleRate.isFinite && rawSampleRate >= 8_000 && rawSampleRate <= 192_000) ? rawSampleRate : 44_100
            let rawChannels = Int(basicDesc?.mChannelsPerFrame ?? 2)
            let channelCount = rawChannels == 1 ? 1 : 2

            let readerAudioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let aacBitRate = request.tool == .compressVideo ? 128_000 : 192_000
            let writerAudioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVEncoderBitRateKey: aacBitRate
            ]

            let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerAudioSettings)
            audioOutput.alwaysCopiesSampleData = false
            if reader.canAdd(audioOutput) && writer.canApply(outputSettings: writerAudioSettings, forMediaType: .audio) {
                let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerAudioSettings)
                audioInput.expectsMediaDataInRealTime = false
                if writer.canAdd(audioInput) {
                    reader.add(audioOutput)
                    writer.add(audioInput)
                    audioPump = StreamPumpBox(output: audioOutput, input: audioInput)
                }
            }
        }

        guard reader.startReading() else {
            throw ConversionError.failed(reader.error?.localizedDescription ?? "Could not read video frames.")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw ConversionError.failed(writer.error?.localizedDescription ?? "Could not start writing video.")
        }

        guard let firstVideoSample = videoOutput.copyNextSampleBuffer() else {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw ConversionError.invalidInput("No video frames were found in the selected range.")
        }

        let firstVideoPTS = CMSampleBufferGetPresentationTimeStamp(firstVideoSample)
        let sessionStart = trimRange?.start ?? firstVideoPTS
        let totalSeconds = max(0.05, trimRange?.duration.seconds ?? duration)
        writer.startSession(atSourceTime: sessionStart)

        let videoPump = StreamPumpBox(output: videoOutput, input: videoInput, pendingSample: firstVideoSample)
        let sessionBox = WriterSessionBox(reader: reader, writer: writer)
        let cancelledBox = LockedBox(false)

        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await Self.pumpMedia(
                            box: videoPump,
                            cancelledBox: cancelledBox,
                            queueLabel: "com.yokai.Honeycrisp.videoWrite",
                            progressHandler: { pts in
                                let fraction = min(0.98, max(0.0, (pts.seconds - sessionStart.seconds) / totalSeconds))
                                progress(fraction)
                            }
                        )
                    }
                    if let audioPump {
                        group.addTask {
                            try await Self.pumpMedia(
                                box: audioPump,
                                cancelledBox: cancelledBox,
                                queueLabel: "com.yokai.Honeycrisp.audioWrite",
                                progressHandler: nil
                            )
                        }
                    }
                    try await group.waitForAll()
                }
                try Task.checkCancellation()
                if reader.status == .failed {
                    throw ConversionError.failed(reader.error?.localizedDescription ?? "Failed while reading video frames.")
                }
                if writer.status == .failed {
                    throw ConversionError.failed(writer.error?.localizedDescription ?? "Failed while writing video frames.")
                }
                await writer.finishWriting()
                if writer.status == .failed {
                    throw ConversionError.failed(writer.error?.localizedDescription ?? "Could not finalize the exported video.")
                }
                progress(1)
            } onCancel: {
                cancelledBox.withLock { $0 = true }
                sessionBox.cancel()
            }
        } catch {
            let writerError = writer.status == .failed ? writer.error : nil
            cancelledBox.withLock { $0 = true }
            sessionBox.cancel()
            try? FileManager.default.removeItem(at: output)
            if !(error is CancellationError), let writerError {
                throw ConversionError.failed(writerError.localizedDescription)
            }
            throw error
        }
    }

    private static func pumpMedia(
        box: StreamPumpBox,
        cancelledBox: LockedBox<Bool>,
        queueLabel: String,
        progressHandler: (@Sendable (CMTime) -> Void)?
    ) async throws {
        let queue = DispatchQueue(label: queueLabel)
        let continuationBox = LockedBox<CheckedContinuation<Void, Error>?>(nil)

        let finishOnce: @Sendable (Result<Void, Error>) -> Void = { result in
            let cont = continuationBox.withLock { current -> CheckedContinuation<Void, Error>? in
                let taken = current
                current = nil
                return taken
            }
            cont?.resume(with: result)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                continuationBox.withLock { $0 = cont }
                if cancelledBox.withLock({ $0 }) || Task.isCancelled {
                    box.input.markAsFinished()
                    finishOnce(.failure(CancellationError()))
                    return
                }
                box.input.requestMediaDataWhenReady(on: queue) {
                    while box.input.isReadyForMoreMediaData {
                        if cancelledBox.withLock({ $0 }) || Task.isCancelled {
                            box.input.markAsFinished()
                            finishOnce(.failure(CancellationError()))
                            return
                        }
                        let sample: CMSampleBuffer?
                        if let pending = box.pendingSample {
                            sample = pending
                            box.pendingSample = nil
                        } else {
                            sample = box.output.copyNextSampleBuffer()
                        }
                        guard let sample else {
                            box.input.markAsFinished()
                            finishOnce(.success(()))
                            return
                        }
                        if let progressHandler {
                            progressHandler(CMSampleBufferGetPresentationTimeStamp(sample))
                        }
                        if !box.input.append(sample) {
                            box.input.markAsFinished()
                            finishOnce(.failure(ConversionError.failed("Video encoder stopped accepting frames.")))
                            return
                        }
                    }
                }
            }
        } onCancel: {
            cancelledBox.withLock { $0 = true }
            finishOnce(.failure(CancellationError()))
        }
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

    static func resolvedTargetFrameRate(sourceFPS: Double, requested: VideoFrameRate) -> Double {
        let safeSourceFPS = (sourceFPS.isFinite && sourceFPS > 0) ? max(1.0, min(240.0, sourceFPS)) : 30.0
        if let target = requested.targetFPS {
            return min(safeSourceFPS, target)
        }
        return safeSourceFPS
    }

    static func frameDuration(forFPS fps: Double) -> CMTime {
        let safeFPS = (fps.isFinite && fps > 0) ? max(1.0, min(240.0, fps)) : 30.0
        let ntscRates: [(Double, CMTime)] = [
            (23.976, CMTime(value: 1001, timescale: 24000)),
            (29.97, CMTime(value: 1001, timescale: 30000)),
            (59.94, CMTime(value: 1001, timescale: 60000)),
            (119.88, CMTime(value: 1001, timescale: 120000))
        ]
        for (rate, time) in ntscRates where abs(safeFPS - rate) < 0.03 {
            return time
        }
        let rounded = safeFPS.rounded()
        if abs(safeFPS - rounded) < 0.05 {
            return CMTime(value: 1, timescale: CMTimeScale(max(1, Int(rounded))))
        }
        return CMTime(value: 1000, timescale: CMTimeScale(max(1, Int((safeFPS * 1000.0).rounded()))))
    }

    private static func evenDimension(_ value: Double) -> Int {
        max(2, Int(floor(value / 2.0)) * 2)
    }

    private static func computeTargetBitRate(
        width: Int,
        height: Int,
        fps: Double,
        codec: VideoCodec,
        isCompress: Bool,
        sourceEstimatedBitRate: Double,
        downscaled: Bool,
        fpsReduced: Bool,
        sourceFPS: Double
    ) -> Int {
        let pixels = Double(max(2, width) * max(2, height))
        let pixelRatio = pixels / (1920.0 * 1080.0)
        let fpsFactor = pow(max(1.0, fps) / 30.0, 0.75)
        let baseH264BitRate = isCompress ? 5_500_000.0 : 10_000_000.0
        let codecFactor = codec == .hevc ? (isCompress ? 0.68 : 0.72) : 1.0
        var target = baseH264BitRate * pixelRatio * fpsFactor * codecFactor

        let minBitRate = isCompress ? 250_000.0 : 500_000.0
        let maxBitRate = isCompress ? 35_000_000.0 : 60_000_000.0

        if isCompress, sourceEstimatedBitRate.isFinite, sourceEstimatedBitRate > 0 {
            let sourceScale = (downscaled ? 0.70 : 1.0) * (fpsReduced ? pow(max(1.0, fps) / max(1.0, sourceFPS), 0.75) : 1.0)
            let relativeCap = sourceEstimatedBitRate * (codec == .hevc ? 0.65 : 0.85) * sourceScale
            target = min(target, max(minBitRate, relativeCap))
        }
        return Int(min(maxBitRate, max(minBitRate, target)).rounded())
    }

    private struct VideoColorInfo {
        let isHDR: Bool
        let writerProperties: [String: String]?
    }

    private static func extractColorInfo(from description: CMFormatDescription?) -> VideoColorInfo {
        guard let description else { return VideoColorInfo(isHDR: false, writerProperties: nil) }
        let primaries = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
        let transfer = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let matrix = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        let isHDR = transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        if let primaries, let transfer, let matrix {
            return VideoColorInfo(
                isHDR: isHDR,
                writerProperties: [
                    AVVideoColorPrimariesKey: primaries,
                    AVVideoTransferFunctionKey: transfer,
                    AVVideoYCbCrMatrixKey: matrix
                ]
            )
        }
        return VideoColorInfo(isHDR: isHDR, writerProperties: nil)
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
