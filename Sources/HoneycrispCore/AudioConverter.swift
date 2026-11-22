import Foundation
@preconcurrency import AVFoundation
import AudioToolbox

public struct AudioConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let isTrim = request.tool == .trimAudio
        let output = FileUtilities.outputURL(
            for: request.source,
            format: request.format,
            in: directory,
            suffix: isTrim ? "trimmed" : nil
        )

        var timeRange: CMTimeRange?
        var trimSeconds: (start: Double, end: Double)?
        if isTrim {
            let asset = AVURLAsset(url: request.source)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else {
                throw ConversionError.invalidInput("This audio file has no playable duration.")
            }
            let start = request.options.trimStart
            let end = request.options.trimEnd ?? duration
            guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.05 else {
                throw ConversionError.invalidInput("Choose a start before the end, inside the audio's duration.")
            }
            let clipEnd = min(duration, end)
            trimSeconds = (start, clipEnd)
            timeRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: clipEnd, preferredTimescale: 600)
            )
        }

        if request.format == .m4a {
            try await extractM4A(request.source, to: output, timeRange: timeRange, progress: progress)
            return [output]
        }
        let source: URL
        let transcodeTrim: (Double, Double)?
        if FileCategory.detect(request.source) == .video {
            source = directory.appendingPathComponent(".audio-intermediate.m4a")
            try await extractM4A(request.source, to: source, timeRange: timeRange) { progress($0 * 0.4) }
            transcodeTrim = nil
        } else {
            source = request.source
            transcodeTrim = trimSeconds
        }
        defer { if source != request.source { try? FileManager.default.removeItem(at: source) } }
        try transcode(source, to: output, format: request.format, trimRange: transcodeTrim) { value in
            progress(source == request.source ? value : 0.4 + value * 0.6)
        }
        return [output]
    }

    private func extractM4A(_ source: URL, to output: URL, timeRange: CMTimeRange? = nil, progress: @escaping ConversionProgress) async throws {
        let asset = AVURLAsset(url: source)
        guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else { throw ConversionError.invalidInput("This file has no audio track to extract.") }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw ConversionError.unsupported("macOS could not decode the audio in this file.") }
        if let timeRange {
            session.timeRange = timeRange
        }
        try await VideoConverter.export(session, to: output, type: .m4a, progress: progress)
    }

    private func transcode(
        _ source: URL,
        to output: URL,
        format: OutputFormat,
        trimRange: (start: Double, end: Double)? = nil,
        progress: @escaping ConversionProgress
    ) throws {
        var input: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(source as CFURL, &input), "open this audio file")
        guard let input else { throw ConversionError.failed("Could not open the audio file.") }
        defer { ExtAudioFileDispose(input) }
        var sourceDescription = AudioStreamBasicDescription()
        var descriptionSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(ExtAudioFileGetProperty(input, kExtAudioFileProperty_FileDataFormat, &descriptionSize, &sourceDescription), "read the audio format")
        let channels = sourceDescription.mChannelsPerFrame
        guard channels > 0, channels <= 32, sourceDescription.mSampleRate > 0 else { throw ConversionError.invalidInput("This audio file has an invalid channel count or sample rate.") }
        var client = AudioStreamBasicDescription(mSampleRate: sourceDescription.mSampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: channels * 4, mFramesPerPacket: 1, mBytesPerFrame: channels * 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        try check(ExtAudioFileSetProperty(input, kExtAudioFileProperty_ClientDataFormat, descriptionSize, &client), "decode the audio")
        var length: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        try check(ExtAudioFileGetProperty(input, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &length), "read the audio duration")

        let effectiveLength: Int64
        if let trimRange {
            let startFrame = max(0, Int64((trimRange.start * sourceDescription.mSampleRate).rounded()))
            let rawEndFrame = Int64((trimRange.end * sourceDescription.mSampleRate).rounded())
            let endFrame = length > 0 ? min(length, rawEndFrame) : rawEndFrame
            if startFrame > 0 {
                try check(ExtAudioFileSeek(input, startFrame), "seek the audio")
            }
            effectiveLength = max(1, endFrame - startFrame)
        } else {
            effectiveLength = length
        }

        if format == .flac {
            try NativeFLACEncoder.encode(input: input, client: client, length: effectiveLength, to: output, progress: progress)
            return
        }
        let fileType: AudioFileTypeID
        var destination: AudioStreamBasicDescription
        switch format {
        case .wav, .caf:
            fileType = format == .wav ? kAudioFileWAVEType : kAudioFileCAFType
            destination = AudioStreamBasicDescription(mSampleRate: client.mSampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: channels * 2, mFramesPerPacket: 1, mBytesPerFrame: channels * 2, mChannelsPerFrame: channels, mBitsPerChannel: 16, mReserved: 0)
        default: throw ConversionError.unsupported("Choose M4A, WAV, FLAC, or CAF.")
        }
        var result: ExtAudioFileRef?
        try check(ExtAudioFileCreateWithURL(output as CFURL, fileType, &destination, nil, 0, &result), "create a \(format.label) file")
        guard let result else { throw ConversionError.failed("Could not create the audio output.") }
        var disposed = false
        defer { if !disposed { ExtAudioFileDispose(result) } }
        try check(ExtAudioFileSetProperty(result, kExtAudioFileProperty_ClientDataFormat, descriptionSize, &client), "set the output audio format")
        let chunkFrames: UInt32 = 8192
        var samples = [Float](repeating: 0, count: Int(chunkFrames * channels))
        var written: Int64 = 0
        while true {
            try Task.checkCancellation()
            if effectiveLength > 0 && written >= effectiveLength { break }
            var frames = effectiveLength > 0 ? UInt32(min(Int64(chunkFrames), effectiveLength - written)) : chunkFrames
            try samples.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                try check(ExtAudioFileRead(input, &frames, &list), "decode the next audio segment")
                if frames > 0 { try check(ExtAudioFileWrite(result, frames, &list), "encode the audio") }
            }
            if frames == 0 { break }
            written += Int64(frames)
            if effectiveLength > 0 { progress(min(0.99, Double(written) / Double(effectiveLength))) }
        }
        let status = ExtAudioFileDispose(result)
        disposed = true
        try check(status, "finish the audio file")
        progress(1)
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw ConversionError.failed("macOS could not \(operation) (audio error \(status)).") }
    }
}
