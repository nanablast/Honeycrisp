import Foundation
import AudioToolbox
import CryptoKit

/// Apple's FLAC encoder can discard the final partial block, including an entire
/// short recording. Write RFC 9639 lossless FLAC frames from Core Audio PCM using
/// CONSTANT, FIXED (orders 0–4 with Rice coding), and VERBATIM subframes.
enum NativeFLACEncoder {
    private struct BitWriter {
        private(set) var bytes: [UInt8]
        private var accumulator: UInt64 = 0
        private var bitCount: Int = 0

        init(initialBytes: [UInt8]) {
            self.bytes = initialBytes
        }

        mutating func writeBits(_ value: UInt64, count: Int) {
            precondition(count >= 0 && count <= 56)
            guard count > 0 else { return }
            let masked = value & ((UInt64(1) << count) - 1)
            accumulator = (accumulator << count) | masked
            bitCount += count
            while bitCount >= 8 {
                let shift = bitCount - 8
                bytes.append(UInt8((accumulator >> shift) & 0xFF))
                bitCount -= 8
                if bitCount == 0 {
                    accumulator = 0
                } else {
                    accumulator &= (UInt64(1) << bitCount) - 1
                }
            }
        }

        mutating func writeSigned(_ value: Int16, bits: Int = 16) {
            writeBits(UInt64(UInt16(bitPattern: value)), count: bits)
        }

        mutating func writeUnary(_ zeros: UInt64) {
            var remaining = zeros
            while remaining > 32 {
                writeBits(0, count: 32)
                remaining -= 32
            }
            if remaining > 0 {
                writeBits(0, count: Int(remaining))
            }
            writeBits(1, count: 1)
        }

        mutating func padToByte() {
            if bitCount > 0 {
                bytes.append(UInt8((accumulator << (8 - bitCount)) & 0xFF))
                accumulator = 0
                bitCount = 0
            }
        }
    }

    private struct FixedPlan {
        let order: Int
        let partitionOrder: Int
        let partitionParams: [Int]
        let residuals: [Int64]
        let totalBits: UInt64
    }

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
            var frameHeader: [UInt8] = [0xFF, 0xF8, (frames == blockSize ? 0xC0 : 0x70) | rateCode, UInt8((channels - 1) << 4 | 0x08)]
            frameHeader.append(contentsOf: utf8Integer(frameNumber))
            if frames != blockSize { frameHeader.append(UInt8((frames - 1) >> 8)); frameHeader.append(UInt8((frames - 1) & 255)) }
            frameHeader.append(crc8(frameHeader))

            var writer = BitWriter(initialBytes: frameHeader)
            var channelBuffer = [Int16](repeating: 0, count: frames)
            for channel in 0..<channels {
                for sample in 0..<frames {
                    channelBuffer[sample] = pcm[sample * channels + channel]
                }
                encodeSubframe(channelBuffer, into: &writer)
            }
            writer.padToByte()
            let crc = crc16(writer.bytes)
            var frameBytes = writer.bytes
            frameBytes.append(UInt8(crc >> 8))
            frameBytes.append(UInt8(crc & 255))
            smallestFrame = min(smallestFrame, frameBytes.count)
            largestFrame = max(largestFrame, frameBytes.count)
            try file.write(contentsOf: Data(frameBytes))
            frameNumber += 1; totalSamples += UInt64(count)
            if length > 0 { progress(min(0.99, Double(totalSamples) / Double(length))) }
        }
        guard totalSamples > 0, totalSamples < (1 << 36) else { throw ConversionError.invalidInput("The audio is empty or too long for FLAC.") }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: header(rate: sampleRate, channels: channels, samples: totalSamples, md5: Array(md5.finalize()), minimumFrame: smallestFrame, maximumFrame: largestFrame))
        try file.synchronize()
        progress(1)
    }

    private static func encodeSubframe(_ samples: [Int16], into writer: inout BitWriter) {
        let frames = samples.count
        guard let firstSample = samples.first else { return }

        if samples.dropFirst().allSatisfy({ $0 == firstSample }) {
            // CONSTANT subframe
            writer.writeBits(0x00, count: 8)
            writer.writeSigned(firstSample)
            return
        }

        let verbatimBits = UInt64(8 + 16 * frames)
        if let bestFixed = selectBestFixedPlan(for: samples, verbatimBits: verbatimBits), bestFixed.totalBits < verbatimBits {
            let p = bestFixed.order
            writer.writeBits(UInt64((0x08 | p) << 1), count: 8)
            for index in 0..<p {
                writer.writeSigned(samples[index])
            }
            writer.writeBits(0, count: 2) // 4-bit RICE residual coding method
            writer.writeBits(UInt64(bestFixed.partitionOrder), count: 4)

            let partitionCount = 1 << bestFixed.partitionOrder
            let partitionLength = frames >> bestFixed.partitionOrder
            var residualOffset = 0
            for partitionIndex in 0..<partitionCount {
                let k = bestFixed.partitionParams[partitionIndex]
                writer.writeBits(UInt64(k), count: 4)
                let countInPartition = partitionIndex == 0 ? (partitionLength - p) : partitionLength
                for _ in 0..<countInPartition {
                    let residual = bestFixed.residuals[residualOffset]
                    residualOffset += 1
                    let folded = foldResidual(residual)
                    writer.writeUnary(folded >> k)
                    writer.writeBits(folded, count: k)
                }
            }
            return
        }

        // VERBATIM subframe fallback
        writer.writeBits(0x02, count: 8)
        for sample in samples {
            writer.writeSigned(sample)
        }
    }

    private static func selectBestFixedPlan(for samples: [Int16], verbatimBits: UInt64) -> FixedPlan? {
        let frames = samples.count
        guard frames >= 8 else { return nil }
        let maxOrder = min(4, frames - 1)
        let partitionOrders = frames == 4096 ? [0, 4] : [0]

        var bestPlan: FixedPlan?
        for order in 0...maxOrder {
            var residuals = [Int64]()
            residuals.reserveCapacity(frames - order)
            switch order {
            case 0:
                for i in 0..<frames {
                    residuals.append(Int64(samples[i]))
                }
            case 1:
                for i in 1..<frames {
                    residuals.append(Int64(samples[i]) - Int64(samples[i - 1]))
                }
            case 2:
                for i in 2..<frames {
                    residuals.append(Int64(samples[i]) - 2 * Int64(samples[i - 1]) + Int64(samples[i - 2]))
                }
            case 3:
                for i in 3..<frames {
                    residuals.append(Int64(samples[i]) - 3 * Int64(samples[i - 1]) + 3 * Int64(samples[i - 2]) - Int64(samples[i - 3]))
                }
            default:
                for i in 4..<frames {
                    residuals.append(Int64(samples[i]) - 4 * Int64(samples[i - 1]) + 6 * Int64(samples[i - 2]) - 4 * Int64(samples[i - 3]) + Int64(samples[i - 4]))
                }
            }

            let folded = residuals.map(foldResidual)
            for partitionOrder in partitionOrders {
                let partitionCount = 1 << partitionOrder
                let partitionLength = frames >> partitionOrder
                guard partitionLength > order else { continue }

                var totalBits = UInt64(8 + 16 * order + 2 + 4)
                var chosenK = [Int]()
                chosenK.reserveCapacity(partitionCount)
                var offset = 0

                for partitionIndex in 0..<partitionCount {
                    let countInPartition = partitionIndex == 0 ? (partitionLength - order) : partitionLength
                    let slice = folded[offset..<(offset + countInPartition)]
                    offset += countInPartition

                    var bestK = 0
                    var bestPartitionBits = UInt64.max
                    for k in 0...14 {
                        var bits = UInt64(4)
                        let fixedCost = UInt64(1 + k)
                        for value in slice {
                            bits += (value >> k) + fixedCost
                            if bits >= bestPartitionBits { break }
                        }
                        if bits < bestPartitionBits {
                            bestPartitionBits = bits
                            bestK = k
                        }
                    }
                    chosenK.append(bestK)
                    totalBits += bestPartitionBits
                    if totalBits >= (bestPlan?.totalBits ?? verbatimBits) { break }
                }

                if totalBits < (bestPlan?.totalBits ?? verbatimBits) {
                    bestPlan = FixedPlan(
                        order: order,
                        partitionOrder: partitionOrder,
                        partitionParams: chosenK,
                        residuals: residuals,
                        totalBits: totalBits
                    )
                }
            }
        }
        return bestPlan
    }

    private static func foldResidual(_ residual: Int64) -> UInt64 {
        residual >= 0 ? (UInt64(residual) << 1) : ((UInt64(-residual) << 1) - 1)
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
