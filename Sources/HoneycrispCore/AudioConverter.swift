import Foundation
@preconcurrency import AVFoundation
import AudioToolbox

public struct AudioConverter: ConversionEngine {
    public init() {}

    public func convert(_ request: ConversionRequest, in directory: URL, progress: @escaping ConversionProgress) async throws -> [URL] {
        let output = FileUtilities.outputURL(for: request.source, format: request.format, in: directory)
        if request.format == .m4a {
            try await extractM4A(request.source, to: output, progress: progress)
            return [output]
        }
        let source: URL
        if FileCategory.detect(request.source) == .video {
            source = directory.appendingPathComponent(".audio-intermediate.m4a")
            try await extractM4A(request.source, to: source) { progress($0 * 0.4) }
        } else { source = request.source }
        defer { if source != request.source { try? FileManager.default.removeItem(at: source) } }
        try transcode(source, to: output, format: request.format) { value in
            progress(source == request.source ? value : 0.4 + value * 0.6)
        }
        return [output]
    }

    private func extractM4A(_ source: URL, to output: URL, progress: @escaping ConversionProgress) async throws {
        let asset = AVURLAsset(url: source)
        guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else { throw ConversionError.invalidInput("This file has no audio track to extract.") }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw ConversionError.unsupported("macOS could not decode the audio in this file.") }
        try await VideoConverter.export(session, to: output, type: .m4a, progress: progress)
    }

    private func transcode(_ source: URL, to output: URL, format: OutputFormat, progress: @escaping ConversionProgress) throws {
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
        if format == .flac {
            try NativeFLACEncoder.encode(input: input, client: client, length: length, to: output, progress: progress)
            return
        }
        let fileType: AudioFileTypeID
        var destination: AudioStreamBasicDescription
        switch format {
        case .wav, .caf:
            fileType = format == .wav ? kAudioFileWAVEType : kAudioFileCAFType
            destination = AudioStreamBasicDescription(mSampleRate: client.mSampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: channels * 2, mFramesPerPacket: 1, mBytesPerFrame: channels * 2, mChannelsPerFrame: channels, mBitsPerChannel: 16, mReserved: 0)
        case .flac:
            fileType = kAudioFileFLACType
            destination = AudioStreamBasicDescription(mSampleRate: client.mSampleRate, mFormatID: kAudioFormatFLAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 16, mReserved: 0)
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
            if length > 0 && written >= length { break }
            var frames = length > 0 ? UInt32(min(Int64(chunkFrames), length - written)) : chunkFrames
            try samples.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                try check(ExtAudioFileRead(input, &frames, &list), "decode the next audio segment")
                if frames > 0 { try check(ExtAudioFileWrite(result, frames, &list), "encode the audio") }
            }
            if frames == 0 { break }
            written += Int64(frames)
            if length > 0 { progress(min(0.99, Double(written) / Double(length))) }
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
