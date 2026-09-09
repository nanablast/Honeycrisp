import Foundation
import AudioToolbox
import CryptoKit

/// Apple's FLAC encoder can discard the final partial block, including an entire
/// short recording. Write standard lossless verbatim FLAC frames from Core Audio
/// PCM instead. These files favor exact samples over compression efficiency.
enum NativeFLACEncoder {
    static func encode(input: ExtAudioFileRef, client: AudioStreamBasicDescription, length: Int64, to url: URL, progress: @escaping ConversionProgress) throws {
        let channels = Int(client.mChannelsPerFrame), sampleRate = Int(client.mSampleRate.rounded())
        guard (1...8).contains(channels), (1...655350).contains(sampleRate) else {
            throw ConversionError.unsupported("FLAC export supports up to 8 channels and sample rates up to 655,350 Hz.")
        }
        try Data().write(to: url, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let blockSize = 4096
        try file.write(contentsOf: header(rate: sampleRate, channels: channels, samples: 0, md5: [UInt8](repeating: 0, count: 16)))
        var samples = [Float](repeating: 0, count: blockSize * channels)
        var frameNumber: UInt64 = 0, totalSamples: UInt64 = 0
        var smallestFrame = Int.max, largestFrame = 0
        var md5 = Insecure.MD5()
        while true {
            try Task.checkCancellation()
            if length > 0 && totalSamples >= length { break }
            var count = length > 0 ? UInt32(min(Int64(blockSize), length - Int64(totalSamples))) : UInt32(blockSize)
            try samples.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                let status = ExtAudioFileRead(input, &count, &list)
                if status != noErr { throw ConversionError.failed("macOS could not decode the audio (error \(status)).") }
            }
            if count == 0 { break }
            let frames = Int(count)
            let pcm: [Int16] = samples.prefix(frames * channels).map { sample in
                guard sample.isFinite else { return 0 }
                return Int16(max(-32768, min(32767, (Double(sample) * 32768).rounded())))
            }
            var md5Bytes = Data(capacity: pcm.count * 2)
            for value in pcm { let bits = UInt16(bitPattern: value); md5Bytes.append(UInt8(bits & 255)); md5Bytes.append(UInt8(bits >> 8)) }
            md5.update(data: md5Bytes)
            let rateCode: UInt8 = [8000: 4, 16000: 5, 22050: 6, 24000: 7, 32000: 8, 44100: 9, 48000: 10, 96000: 11][sampleRate] ?? 0
            var frame: [UInt8] = [0xFF, 0xF8, (frames == blockSize ? 0xC0 : 0x70) | rateCode, UInt8((channels - 1) << 4 | 0x08)]
            frame.append(contentsOf: utf8Integer(frameNumber))
            if frames != blockSize { frame.append(UInt8((frames - 1) >> 8)); frame.append(UInt8((frames - 1) & 255)) }
            frame.append(crc8(frame))
            for channel in 0..<channels {
                frame.append(0x02) // verbatim subframe, no wasted bits
                for sample in 0..<frames {
                    let bits = UInt16(bitPattern: pcm[sample * channels + channel])
                    frame.append(UInt8(bits >> 8)); frame.append(UInt8(bits & 255))
                }
            }
            let crc = crc16(frame)
            frame.append(UInt8(crc >> 8)); frame.append(UInt8(crc & 255))
            smallestFrame = min(smallestFrame, frame.count); largestFrame = max(largestFrame, frame.count)
            try file.write(contentsOf: Data(frame))
            frameNumber += 1; totalSamples += UInt64(count)
            if length > 0 { progress(min(0.99, Double(totalSamples) / Double(length))) }
        }
        guard totalSamples > 0, totalSamples < (1 << 36) else { throw ConversionError.invalidInput("The audio is empty or too long for FLAC.") }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: header(rate: sampleRate, channels: channels, samples: totalSamples, md5: Array(md5.finalize()), minimumFrame: smallestFrame, maximumFrame: largestFrame))
        try file.synchronize()
        progress(1)
    }

    private static func header(rate: Int, channels: Int, samples: UInt64, md5: [UInt8], minimumFrame: Int = 0, maximumFrame: Int = 0) -> Data {
        var bytes: [UInt8] = [0x66, 0x4C, 0x61, 0x43, 0, 0, 0, 34]
        bytes += [0x10, 0, 0x10, 0]
        for size in [minimumFrame, maximumFrame] { for shift in [16, 8, 0] { bytes.append(UInt8((size >> shift) & 255)) } }
        let info = UInt64(rate) << 44 | UInt64(channels - 1) << 41 | UInt64(15) << 36 | samples
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((info >> shift) & 255)) }
        bytes += md5
        bytes += [0x84, 0, 0, 18, 10, 0, 0, 0] + Array("Honeycrisp".utf8) + [0, 0, 0, 0]
        return Data(bytes)
    }

    private static func utf8Integer(_ value: UInt64) -> [UInt8] {
        if value < 0x80 { return [UInt8(value)] }
        let count: Int
        if value < 0x800 { count = 2 } else if value < 0x10000 { count = 3 } else if value < 0x200000 { count = 4 } else if value < 0x4000000 { count = 5 } else { count = 6 }
        var bytes = [UInt8](repeating: 0, count: count), remaining = value
        for index in stride(from: count - 1, through: 1, by: -1) { bytes[index] = 0x80 | UInt8(remaining & 0x3F); remaining >>= 6 }
        bytes[0] = UInt8(0xFF << (8 - count) & 0xFF) | UInt8(remaining)
        return bytes
    }

    private static func crc8(_ bytes: [UInt8]) -> UInt8 {
        var crc: UInt8 = 0
        for byte in bytes { crc ^= byte; for _ in 0..<8 { crc = crc & 0x80 != 0 ? (crc &<< 1) ^ 0x07 : crc &<< 1 } }
        return crc
    }
    private static func crc16(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes { crc ^= UInt16(byte) << 8; for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc &<< 1) ^ 0x8005 : crc &<< 1 } }
        return crc
    }
}
