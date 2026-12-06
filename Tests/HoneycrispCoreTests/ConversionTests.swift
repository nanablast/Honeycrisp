import Testing
import Foundation
import CoreGraphics
import CoreText
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import PDFKit
@testable import HoneycrispCore

private struct Fixture {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Honeycrisp-conversion-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
    var output: URL { root.appendingPathComponent("output") }
    func image(width: Int = 240, height: Int = 120) throws -> URL {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.96, green: 0.22, blue: 0.24, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        let url = root.appendingPathComponent("apple.png")
        try ImageConverter.write(context.makeImage()!, to: url, format: .png)
        return url
    }
    func pdf(pages: Int = 3) throws -> URL {
        let url = root.appendingPathComponent("document.pdf")
        var box = CGRect(x: 0, y: 0, width: 72, height: 144)
        let context = CGContext(url as CFURL, mediaBox: &box, nil)!
        for page in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: CGFloat(page) / CGFloat(pages), green: 0.3, blue: 0.6, alpha: 1))
            context.fill(box)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }
    func wav() throws -> URL {
        let frames = 4410
        var data = Data()
        func ascii(_ string: String) { data.append(Data(string.utf8)) }
        func u32(_ value: UInt32) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        ascii("RIFF"); u32(UInt32(36 + frames * 2)); ascii("WAVEfmt "); u32(16); u16(1); u16(1); u32(44100); u32(88200); u16(2); u16(16); ascii("data"); u32(UInt32(frames * 2))
        for frame in 0..<frames { u16(UInt16(bitPattern: Int16(sin(Double(frame) * 440 * 2 * .pi / 44100) * 14000))) }
        let url = root.appendingPathComponent("tone.wav")
        try data.write(to: url)
        return url
    }
    func video() throws -> URL {
        let bundled = Bundle.module.url(forResource: "clip", withExtension: "mov", subdirectory: "Fixtures")!
        let url = root.appendingPathComponent("clip.mov")
        try FileManager.default.copyItem(at: bundled, to: url)
        return url
    }
    func syntheticVideo(
        fps: Int = 60,
        width: Int = 320,
        height: Int = 180,
        seconds: Double = 1.2,
        includeAudio: Bool = true,
        name: String = "clip60.mov"
    ) async throws -> URL {
        let url = root.appendingPathComponent(name)
        let videoOnlyURL = includeAudio ? root.appendingPathComponent("video-only-\(UUID().uuidString)-\(name)") : url
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: videoOnlyURL)

        let writer = try AVAssetWriter(outputURL: videoOnlyURL, fileType: .mov)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_800_000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(videoInput)

        guard writer.startWriting() else {
            throw writer.error ?? ConversionError.failed("Could not start synthetic video writer.")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(2, Int((seconds * Double(fps)).rounded()))
        for frameIndex in 0..<totalFrames {
            while !videoInput.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw writer.error ?? ConversionError.failed("Synthetic video writer stopped unexpectedly.")
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            var maybeBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
                &maybeBuffer
            )
            guard status == kCVReturnSuccess, let pb = maybeBuffer else {
                throw ConversionError.failed("Could not create test pixel buffer.")
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                if let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                ) {
                    ctx.setFillColor(CGColor(red: 0.12, green: 0.25, blue: 0.45, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                    ctx.setFillColor(CGColor(red: 0.95, green: 0.45, blue: 0.15, alpha: 1))
                    let barX = CGFloat((frameIndex * 9) % max(1, width - 32))
                    ctx.fill(CGRect(x: barX, y: 20, width: 32, height: CGFloat(height - 40)))
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
            guard adaptor.append(pb, withPresentationTime: pts) else {
                throw writer.error ?? ConversionError.failed("Failed appending synthetic video frame \(frameIndex).")
            }
        }
        videoInput.markAsFinished()

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? ConversionError.failed("Could not finish synthetic video-only fixture.")
        }

        if !includeAudio {
            return url
        }

        defer { try? FileManager.default.removeItem(at: videoOnlyURL) }
        let videoAsset = AVURLAsset(url: videoOnlyURL)
        let audioSourceURL = Bundle.module.url(forResource: "clip", withExtension: "mov", subdirectory: "Fixtures")!
        let audioAsset = AVURLAsset(url: audioSourceURL)

        let composition = AVMutableComposition()
        let srcVideoTrack = try #require(try await videoAsset.loadTracks(withMediaType: .video).first)
        let videoDuration = try await videoAsset.load(.duration)
        let compVideoTrack = try #require(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        try compVideoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: srcVideoTrack, at: .zero)

        let srcAudioTrack = try #require(try await audioAsset.loadTracks(withMediaType: .audio).first)
        let audioAssetDuration = try await srcAudioTrack.load(.timeRange).duration
        let compAudioTrack = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        var cursor = CMTime.zero
        while cursor < videoDuration {
            let remaining = videoDuration - cursor
            let slice = CMTimeMinimum(audioAssetDuration, remaining)
            guard slice.seconds > 0 else { break }
            try compAudioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: slice), of: srcAudioTrack, at: cursor)
            cursor = cursor + slice
        }

        let session = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await session.export(to: url, as: .mov)
        return url
    }
}

@Suite(.serialized)
struct ConversionTests {
    @Test func nativeImageEncodersProduceReadableCopies() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.image()
        let original = try Data(contentsOf: source)
        for format: OutputFormat in [.jpg, .heic, .tiff, .gif] {
            let results = try await ConversionService().convert(.init(source: source, format: format), in: fixture.output.appendingPathComponent(format.rawValue))
            let decoded = try await ImageConverter.loadImage(results[0])
            #expect(decoded.width == 240 && decoded.height == 120)
        }
        #expect(try Data(contentsOf: source) == original)
    }

    @Test func resizeAndCropChangeActualPixelDimensions() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.image()
        var options = ConversionOptions(); options.width = 90; options.height = 45
        let resized = try await ConversionService().convert(.init(source: source, format: .png, tool: .resizeImage, options: options), in: fixture.output)
        let image = try await ImageConverter.loadImage(resized[0])
        #expect(image.width == 90 && image.height == 45)
        options = ConversionOptions(); options.crop = NormalizedCrop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cropped = try await ConversionService().convert(.init(source: source, format: .png, tool: .cropImage, options: options), in: fixture.output)
        let crop = try await ImageConverter.loadImage(cropped[0])
        #expect(crop.width == 120 && crop.height == 60)
    }

    @Test func exifRotationIsAppliedBeforeConversion() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let png = try fixture.image(width: 80, height: 40)
        let original = try await ImageConverter.loadImage(png)
        let source = fixture.root.appendingPathComponent("rotated.jpg")
        let destination = CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, original, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let results = try await ConversionService().convert(.init(source: source, format: .png), in: fixture.output)
        let image = try await ImageConverter.loadImage(results[0])
        #expect(image.width == 40 && image.height == 80)
    }

    @Test func svgAndWebPInputsRasterize() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let svg = fixture.root.appendingPathComponent("shapes.svg")
        try "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"80\"><rect width=\"120\" height=\"80\" fill=\"orange\"/><circle cx=\"60\" cy=\"40\" r=\"25\" fill=\"red\"/></svg>".write(to: svg, atomically: true, encoding: .utf8)
        let result = try await ConversionService().convert(.init(source: svg, format: .png), in: fixture.output)
        let image = try await ImageConverter.loadImage(result[0])
        #expect(image.width == 120 && image.height == 80)
        let webp = Bundle.module.url(forResource: "sample", withExtension: "webp", subdirectory: "Fixtures")!
        let webpResult = try await ConversionService().convert(.init(source: webp, format: .png), in: fixture.output)
        let webpImage = try await ImageConverter.loadImage(webpResult[0])
        #expect(webpImage.width == 96 && webpImage.height == 64)
    }

    @Test func pdfRendersEveryPageAt300DPIAndSplits() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let pdf = try fixture.pdf()
        let images = try await ConversionService().convert(.init(source: pdf, format: .png), in: fixture.output)
        #expect(images.count == 3)
        for url in images {
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == 300)
            #expect(properties[kCGImagePropertyPixelHeight] as? Int == 600)
            #expect(abs((properties[kCGImagePropertyDPIWidth] as? Double ?? 0) - 300) < 1)
        }
        var options = ConversionOptions(); options.pages = [2, 0]
        let split = try await ConversionService().convert(.init(source: pdf, format: .pdf, tool: .splitPDF, options: options), in: fixture.output)
        #expect(split.count == 2)
        #expect(split[0].lastPathComponent.contains("003"))
        #expect(PDFDocument(url: split[0])?.pageCount == 1)
    }

    @Test func textPDFRoundTripAndMerge() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = fixture.root.appendingPathComponent("notes.txt")
        try "Hello Honeycrisp\nLocal files, less busywork.\n你好，苹果。".write(to: source, atomically: true, encoding: .utf8)
        let first = try await ConversionService().convert(.init(source: source, format: .pdf), in: fixture.output)
        let extracted = try await ConversionService().convert(.init(source: first[0], format: .txt), in: fixture.output)
        let text = try String(contentsOf: extracted[0], encoding: .utf8)
        #expect(text.contains("Hello Honeycrisp"))
        #expect(text.contains("你好"))
        let merged = try await ConversionService().convert(.init(sources: [first[0], first[0]], format: .pdf, tool: .mergePDF), in: fixture.output)
        #expect(PDFDocument(url: merged[0])?.pageCount == 2)
    }

    @Test func audioFormatsCanBeDecodedAfterEncoding() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.wav()
        for format: OutputFormat in [.m4a, .flac, .caf] {
            let output = try await ConversionService().convert(.init(source: source, format: format), in: fixture.output)
            let audio: AVAudioFile
            do { audio = try AVAudioFile(forReading: output[0]) }
            catch {
                let debug = URL(fileURLWithPath: "/private/tmp/Honeycrisp-audio-\(UUID().uuidString).\(format.fileExtension)")
                try FileManager.default.copyItem(at: output[0], to: debug)
                throw ConversionError.failed("Unreadable \(format.label) at \(debug.path): \(error)")
            }
            #expect(audio.processingFormat.channelCount == 1)
            #expect(audio.length > 0)
            #expect(abs(Double(audio.length) / audio.processingFormat.sampleRate - 0.1) < 0.06)
            let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: UInt32(audio.length))!
            try audio.read(into: buffer)
            #expect(buffer.frameLength > 0, "\(format.label) must contain decodable samples")
            let wav = try await ConversionService().convert(.init(source: output[0], format: .wav), in: fixture.output)
            do {
                let length = try AVAudioFile(forReading: wav[0]).length
                if length == 0 {
                    let debug = URL(fileURLWithPath: "/private/tmp/Honeycrisp-roundtrip-\(UUID().uuidString).\(format.fileExtension)")
                    try FileManager.default.copyItem(at: output[0], to: debug)
                    throw ConversionError.failed("WAV decoded zero samples from \(debug.path)")
                }
            }
            catch { throw ConversionError.failed("Unreadable WAV made from \(format.label): \(error)") }
        }
    }

    @Test func externalShortFLACDecodesWithoutDroppingSamples() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = Bundle.module.url(forResource: "short", withExtension: "flac", subdirectory: "Fixtures")!
        let audio = try AVAudioFile(forReading: source)
        let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8192)!
        try audio.read(into: buffer)
        #expect(buffer.frameLength == 4410)
        let result = try await ConversionService().convert(.init(source: source, format: .wav), in: fixture.output)
        #expect(try AVAudioFile(forReading: result[0]).length == 4410)
    }

    @Test func videoConversionTrimCropAndGIF() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.video()
        let mp4 = try await ConversionService().convert(.init(source: source, format: .mp4), in: fixture.output)
        let asset = AVURLAsset(url: mp4[0])
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 1.25) < 0.15)
        var options = ConversionOptions(); options.trimStart = 0.2; options.trimEnd = 0.8
        let trimmed = try await ConversionService().convert(.init(source: source, format: .mp4, tool: .trimVideo, options: options), in: fixture.output)
        #expect(abs(try await AVURLAsset(url: trimmed[0]).load(.duration).seconds - 0.6) < 0.08)
        options = ConversionOptions(); options.crop = NormalizedCrop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cropped = try await ConversionService().convert(.init(source: source, format: .mp4, tool: .cropVideo, options: options), in: fixture.output)
        let track = try await AVURLAsset(url: cropped[0]).loadTracks(withMediaType: .video).first!
        let size = try await track.load(.naturalSize)
        #expect(size.width == 160 && size.height == 90)
        let gif = try await ConversionService().convert(.init(source: source, format: .gif), in: fixture.output)
        let gifSource = CGImageSourceCreateWithURL(gif[0] as CFURL, nil)!
        #expect(CGImageSourceGetCount(gifSource) >= 12)
    }

    @Test func videoAudioExtractionAndHEVC() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.video()
        let audio = try await ConversionService().convert(.init(source: source, format: .flac), in: fixture.output)
        #expect(try AVAudioFile(forReading: audio[0]).length > 10000)
        var options = ConversionOptions(); options.codec = .hevc
        let video = try await ConversionService().convert(.init(source: source, format: .mp4, options: options), in: fixture.output)
        let track = try await AVURLAsset(url: video[0]).loadTracks(withMediaType: .video).first!
        let description = try await track.load(.formatDescriptions).first!
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_HEVC)
    }

    @Test func archivesRoundTripWithoutChangingOriginal() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = fixture.root.appendingPathComponent("notes with spaces.txt")
        let contents = "Keep this original. 你好。"
        try contents.write(to: source, atomically: true, encoding: .utf8)
        for format: OutputFormat in [.zip, .tar, .gzip] {
            let archive = try await ConversionService().convert(.init(source: source, format: format), in: fixture.output.appendingPathComponent(format.rawValue))
            let extracted = try await ConversionService().convert(.init(source: archive[0], format: .extract), in: fixture.output.appendingPathComponent("extracted-\(format.rawValue)"))
            let result = FileCategory.detect(extracted[0]) == .folder ? extracted[0].appendingPathComponent(source.lastPathComponent) : extracted[0]
            if !FileManager.default.fileExists(atPath: result.path) {
                let entries = try FileManager.default.subpathsOfDirectory(atPath: extracted[0].path)
                throw ConversionError.failed("Unexpected \(format.label) archive layout: \(entries)")
            }
            #expect(try String(contentsOf: result, encoding: .utf8) == contents)
        }
        #expect(try String(contentsOf: source, encoding: .utf8) == contents)
    }

    @Test func maliciousArchiveIsRejectedBeforeExtraction() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = Bundle.module.url(forResource: "unsafe", withExtension: "zip", subdirectory: "Fixtures")!
        await #expect(throws: ConversionError.self) {
            _ = try await ConversionService().convert(.init(source: source, format: .extract), in: fixture.output)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("escaped.txt").path))
    }

    @Test func cancellationDoesNotCreateOutput() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.image()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ConversionService().convert(.init(source: source, format: .jpg), in: fixture.output)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    @Test func animatedGIFResizeAndCropPreserveFramesAndDelays() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let gifURL = fixture.root.appendingPathComponent("anim.gif")
        let delays: [Double] = [0.12, 0.24, 0.36]
        let destination = try #require(CGImageDestinationCreateWithURL(
            gifURL as CFURL, UTType.gif.identifier as CFString, delays.count, nil
        ))
        CGImageDestinationSetProperties(
            destination,
            [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 2]] as CFDictionary
        )
        for (index, delay) in delays.enumerated() {
            let ctx = try #require(CGContext(
                data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(red: CGFloat(index) * 0.3 + 0.2, green: 0.4, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
            let frameImage = try #require(ctx.makeImage())
            CGImageDestinationAddImage(
                destination,
                frameImage,
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
            )
        }
        #expect(CGImageDestinationFinalize(destination))

        var resizeOptions = ConversionOptions()
        resizeOptions.width = 40
        resizeOptions.height = 20
        let resized = try await ConversionService().convert(
            .init(source: gifURL, format: .gif, tool: .resizeImage, options: resizeOptions),
            in: fixture.output.appendingPathComponent("resized")
        )
        let resizedSource = try #require(CGImageSourceCreateWithURL(resized[0] as CFURL, nil))
        #expect(CGImageSourceGetCount(resizedSource) == 3)
        let containerProps = CGImageSourceCopyProperties(resizedSource, nil) as? [CFString: Any]
        let containerGIF = containerProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        #expect((containerGIF?[kCGImagePropertyGIFLoopCount] as? NSNumber)?.intValue == 2)
        for (index, expectedDelay) in delays.enumerated() {
            let frameImage = try #require(CGImageSourceCreateImageAtIndex(resizedSource, index, nil))
            #expect(frameImage.width == 40 && frameImage.height == 20)
            let props = CGImageSourceCopyPropertiesAtIndex(resizedSource, index, nil) as? [CFString: Any]
            let gifProps = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let actualDelay = (gifProps?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0
            #expect(abs(actualDelay - expectedDelay) < 0.02)
        }

        var cropOptions = ConversionOptions()
        cropOptions.crop = NormalizedCrop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cropped = try await ConversionService().convert(
            .init(source: gifURL, format: .gif, tool: .cropImage, options: cropOptions),
            in: fixture.output.appendingPathComponent("cropped")
        )
        let croppedSource = try #require(CGImageSourceCreateWithURL(cropped[0] as CFURL, nil))
        #expect(CGImageSourceGetCount(croppedSource) == 3)
        let croppedFrame = try #require(CGImageSourceCreateImageAtIndex(croppedSource, 1, nil))
        #expect(croppedFrame.width == 40 && croppedFrame.height == 20)
    }

    @Test func videoFrameDurationFallbackAndTrimmedGIF() async throws {
        #expect(VideoConverter.resolvedFrameDuration(nominalFrameRate: 0, minFrameDuration: .invalid) == CMTime(value: 1, timescale: 30))
        #expect(VideoConverter.resolvedFrameDuration(nominalFrameRate: .nan, minFrameDuration: CMTime(value: 1, timescale: 24)) == CMTime(value: 1, timescale: 24))
        #expect(VideoConverter.resolvedFrameDuration(nominalFrameRate: .infinity, minFrameDuration: .indefinite) == CMTime(value: 1, timescale: 30))
        #expect(VideoConverter.resolvedFrameDuration(nominalFrameRate: 29.97, minFrameDuration: .invalid) == CMTime(value: 1, timescale: 30))
        #expect(VideoConverter.resolvedFrameDuration(nominalFrameRate: 120, minFrameDuration: .invalid) == CMTime(value: 1, timescale: 120))

        #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/a.avi")) == .video)
        #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/b.mpg")) == .video)
        #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/c.ts")) == .video)
        #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/d.3gp")) == .video)
        #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/e.aac")) == .audio)
        #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/f.mkv")) == .other)

        let fixture = try Fixture(); defer { fixture.clean() }
        let source = try fixture.video()
        var options = ConversionOptions()
        options.trimStart = 0.2
        options.trimEnd = 0.7
        options.gifFrameRate = 10
        let gif = try await ConversionService().convert(
            .init(source: source, format: .gif, options: options),
            in: fixture.output
        )
        let gifSource = try #require(CGImageSourceCreateWithURL(gif[0] as CFURL, nil))
        let count = CGImageSourceGetCount(gifSource)
        #expect(count >= 4 && count <= 6)
    }

    @Test func flacEncoderCompressesLosslesslyForMonoStereoAndShortClips() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }

        // Test mono (4410 frames), stereo (10000 frames -> hits full 4096-frame + partial block), and short clip (120 frames)
        let cases: [(name: String, channels: Int, frames: Int, checkRatio: Bool)] = [
            ("mono", 1, 4410, true),
            ("stereo", 2, 10000, true),
            ("tiny", 1, 120, false)
        ]

        for entry in cases {
            let wavURL = fixture.root.appendingPathComponent("\(entry.name).wav")
            var expectedSamples: [Int16] = []
            expectedSamples.reserveCapacity(entry.frames * entry.channels)
            for frame in 0..<entry.frames {
                let sample = Int16(sin(Double(frame) * 440 * 2 * .pi / 44100) * 14000)
                for channel in 0..<entry.channels {
                    let value = channel == 0 ? sample : Int16(sample / 2)
                    expectedSamples.append(value)
                }
            }

            var data = Data()
            func ascii(_ s: String) { data.append(Data(s.utf8)) }
            func u32(_ v: UInt32) { var l = v.littleEndian; withUnsafeBytes(of: &l) { data.append(contentsOf: $0) } }
            func u16(_ v: UInt16) { var l = v.littleEndian; withUnsafeBytes(of: &l) { data.append(contentsOf: $0) } }
            let byteRate = UInt32(44100 * entry.channels * 2)
            let blockAlign = UInt16(entry.channels * 2)
            let dataSize = UInt32(expectedSamples.count * 2)
            ascii("RIFF"); u32(36 + dataSize); ascii("WAVEfmt "); u32(16); u16(1)
            u16(UInt16(entry.channels)); u32(44100); u32(byteRate); u16(blockAlign); u16(16)
            ascii("data"); u32(dataSize)
            for s in expectedSamples { u16(UInt16(bitPattern: s)) }
            try data.write(to: wavURL)

            let outDir = fixture.output.appendingPathComponent(entry.name)
            let flacOutputs = try await ConversionService().convert(.init(source: wavURL, format: .flac), in: outDir)
            let flacURL = flacOutputs[0]
            if entry.checkRatio {
                let flacSize = (try flacURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let wavSize = (try wavURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1
                #expect(Double(flacSize) < Double(wavSize) * 0.65, "\(entry.name) FLAC size \(flacSize) should compress well under WAV size \(wavSize)")
            }

            let audio = try AVAudioFile(
                forReading: flacURL,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
            #expect(audio.length == Int64(entry.frames))
            let pcmBuffer = try #require(AVAudioPCMBuffer(
                pcmFormat: audio.processingFormat,
                frameCapacity: AVAudioFrameCount(entry.frames)
            ))
            try audio.read(into: pcmBuffer)
            #expect(Int(pcmBuffer.frameLength) == entry.frames)
            let channelData = try #require(pcmBuffer.int16ChannelData)
            let decoded = Array(UnsafeBufferPointer(start: channelData[0], count: entry.frames * entry.channels))
            #expect(decoded == expectedSamples)
        }
    }

    @Test func textToPDFDecodesGB18030AndUTF16WithCJK() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }

        let gb18030Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let gbURL = fixture.root.appendingPathComponent("gb18030.txt")
        let gbText = "测试中文编码转换 PDF 输出"
        try #require(gbText.data(using: gb18030Encoding)).write(to: gbURL)
        let gbPDF = try await ConversionService().convert(
            .init(source: gbURL, format: .pdf),
            in: fixture.output.appendingPathComponent("gb")
        )
        let gbExtracted = PDFDocument(url: gbPDF[0])?.string ?? ""
        #expect(gbExtracted.contains("测试中文编码转换"))

        let utf16URL = fixture.root.appendingPathComponent("utf16le.txt")
        let utf16Text = "UTF-16 文本：你好 Honeycrisp"
        var utf16Bytes = Data([0xFF, 0xFE])
        utf16Bytes.append(try #require(utf16Text.data(using: .utf16LittleEndian)))
        try utf16Bytes.write(to: utf16URL)
        let utf16PDF = try await ConversionService().convert(
            .init(source: utf16URL, format: .pdf),
            in: fixture.output.appendingPathComponent("utf16")
        )
        let utf16Extracted = PDFDocument(url: utf16PDF[0])?.string ?? ""
        #expect(utf16Extracted.contains("Honeycrisp"))
        #expect(utf16Extracted.contains("你好"))
    }

    @Test func archiveAllowsFilenameContainingLinkToWhileRejectingRealLinks() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let stage = fixture.root.appendingPathComponent("stage", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)

        let normalFile = stage.appendingPathComponent("my link to report.txt")
        try "Safe report".write(to: normalFile, atomically: true, encoding: .utf8)

        let validTar = fixture.root.appendingPathComponent("safe.tar")
        _ = try await SystemProcess.run("/usr/bin/tar", ["-cf", validTar.path, "-C", stage.path, normalFile.lastPathComponent], cwd: fixture.root)
        let extracted = try await ConversionService().convert(
            .init(source: validTar, format: .extract),
            in: fixture.output.appendingPathComponent("safe-out")
        )
        #expect(try String(contentsOf: extracted[0].appendingPathComponent("my link to report.txt"), encoding: .utf8) == "Safe report")

        let symlink = stage.appendingPathComponent("sym.txt")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: normalFile.lastPathComponent)
        let symTar = fixture.root.appendingPathComponent("sym.tar")
        _ = try await SystemProcess.run("/usr/bin/tar", ["-cf", symTar.path, "-C", stage.path, symlink.lastPathComponent], cwd: fixture.root)
        await #expect(throws: ConversionError.self) {
            _ = try await ConversionService().convert(
                .init(source: symTar, format: .extract),
                in: fixture.output.appendingPathComponent("sym-out")
            )
        }

        let hardlink = stage.appendingPathComponent("hard.txt")
        try FileManager.default.linkItem(at: normalFile, to: hardlink)
        let hardTar = fixture.root.appendingPathComponent("hard.tar")
        _ = try await SystemProcess.run("/usr/bin/tar", ["-cf", hardTar.path, "-C", stage.path, normalFile.lastPathComponent, hardlink.lastPathComponent], cwd: fixture.root)
        await #expect(throws: ConversionError.self) {
            _ = try await ConversionService().convert(
                .init(source: hardTar, format: .extract),
                in: fixture.output.appendingPathComponent("hard-out")
            )
        }
    }

    @Test func markdownToPDFRendersFormattedElementsAndPreservesText() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        _ = try fixture.image(width: 120, height: 60) // creates apple.png beside markdown source

        let md = """
        ---
        title: Honeycrisp Notes
        author: Test
        ---

        # Heading One 标题一

        ## Heading Two 二级标题

        Paragraph with **bold**, *italic*, ~~strike~~, `inlineCode`, and [Honeycrisp](https://example.com).

        - Bullet item
          - Nested bullet
        1. Ordered first
        2. Ordered second
        - [x] Finished task
        - [ ] Open task

        > Quoted line with **emphasis**.

        ```swift
        let answer = 42

        print(answer)
        ```

        | Column A | Column B |
        | :--- | ---: |
        | Alpha | 100 |
        | 中文单元格 | 200 |

        ---

        ![Apple sample](apple.png)
        """
        let mdURL = fixture.root.appendingPathComponent("notes.md")
        try md.write(to: mdURL, atomically: true, encoding: .utf8)

        let outputs = try await ConversionService().convert(.init(source: mdURL, format: .pdf), in: fixture.output)
        let pdfURL = outputs[0]
        let doc = try #require(PDFDocument(url: pdfURL))
        #expect(doc.pageCount >= 1)

        let fullText = (0..<doc.pageCount).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n")
        #expect(fullText.contains("Heading One 标题一"))
        #expect(fullText.contains("Heading Two 二级标题"))
        #expect(fullText.contains("bold"))
        #expect(fullText.contains("inlineCode"))
        #expect(fullText.contains("Bullet item"))
        #expect(fullText.contains("Ordered second"))
        #expect(fullText.contains("Finished task"))
        #expect(fullText.contains("Quoted line"))
        #expect(fullText.contains("let answer = 42"))
        #expect(fullText.contains("中文单元格"))
        #expect(!fullText.contains("# Heading One"))
        #expect(!fullText.contains("**bold**"))
        #expect(!fullText.contains("```swift"))
        #expect(!fullText.contains("| :---"))
        #expect(!fullText.contains("title: Honeycrisp Notes"))

        let page0 = try #require(doc.page(at: 0))
        let hasLink = page0.annotations.contains { $0.url?.absoluteString == "https://example.com" }
        #expect(hasLink)

        // Verify page actually rendered visible non-white pixels (image, code box, text, etc.)
        let thumb = page0.thumbnail(of: CGSize(width: 120, height: 170), for: .mediaBox)
        let cg = try #require(thumb.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let dataProvider = try #require(cg.dataProvider)
        let pixelData = try #require(dataProvider.data) as Data
        let hasNonWhite = pixelData.contains { $0 < 245 }
        #expect(hasNonWhite)
    }

    @Test func markdownToPDFPaginatesLongTableWithRepeatedHeader() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        var lines: [String] = [
            "# Long Table Report",
            "",
            "| ItemKey | Description |",
            "| :--- | :--- |"
        ]
        for row in 1...48 {
            lines.append("| RowKey-\(row) | Detailed description line number \(row) with enough content to fill table height cleanly |")
        }
        lines.append("")
        lines.append("```")
        for line in 1...12 {
            lines.append("code line \(line)")
        }
        lines.append("```")

        let mdURL = fixture.root.appendingPathComponent("long.md")
        try lines.joined(separator: "\n").write(to: mdURL, atomically: true, encoding: .utf8)

        let outputs = try await ConversionService().convert(.init(source: mdURL, format: .pdf), in: fixture.output)
        let doc = try #require(PDFDocument(url: outputs[0]))
        #expect(doc.pageCount >= 2)
        let page0Text = doc.page(at: 0)?.string ?? ""
        let page1Text = doc.page(at: 1)?.string ?? ""
        #expect(page0Text.contains("ItemKey"))
        #expect(page1Text.contains("ItemKey"))
        #expect(page1Text.contains("RowKey-48") || (doc.pageCount >= 3 && (doc.page(at: 2)?.string ?? "").contains("RowKey-48")))
    }

    @Test func markdownExtensionAndGB18030MarkdownDecodeCleanly() async throws {
        let url = URL(fileURLWithPath: "/tmp/readme.markdown")
        #expect(FileCategory.detect(url) == .text)

        let fixture = try Fixture(); defer { fixture.clean() }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let mdURL = fixture.root.appendingPathComponent("chinese.markdown")
        let mdText = "# 中文文档\n\n- 第一条 **加粗内容**\n- 第二条 `代码示例`"
        try #require(mdText.data(using: gb18030)).write(to: mdURL)

        let outputs = try await ConversionService().convert(.init(source: mdURL, format: .pdf), in: fixture.output)
        let doc = try #require(PDFDocument(url: outputs[0]))
        let text = doc.page(at: 0)?.string ?? ""
        #expect(text.contains("中文文档"))
        #expect(text.contains("加粗内容"))
        #expect(text.contains("代码示例"))
        #expect(!text.contains("# 中文文档"))
    }

    @Test func csvToPDFRendersTableWithQuotesMultilineCellsAndRepeatedHeader() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        var lines: [String] = [
            "Product,Description,Price,Change",
            "\"Apple, Red\",\"12\"\" Display\",\"$1,299.00\",12.5%",
            "\"笔记 Note\",\"Line 1\nLine 2\",¥500,-3.2%"
        ]
        for row in 3...48 {
            lines.append("\"Item \(row)\",\"Detail description number \(row) with long text wrap\",\((Double(row) * 10.5)),\(row)%")
        }
        let csvURL = fixture.root.appendingPathComponent("sales.csv")
        try ("\u{FEFF}" + lines.joined(separator: "\r\n")).write(to: csvURL, atomically: true, encoding: .utf8)

        let outputs = try await ConversionService().convert(.init(source: csvURL, format: .pdf), in: fixture.output)
        let doc = try #require(PDFDocument(url: outputs[0]))
        #expect(doc.pageCount >= 2)

        let page0 = try #require(doc.page(at: 0))
        let bounds = page0.bounds(for: .mediaBox)
        #expect(bounds.width < bounds.height) // Portrait A4 for 4 columns

        let page0Text = page0.string ?? ""
        let page1Text = doc.page(at: 1)?.string ?? ""
        #expect(page0Text.contains("Product"))
        #expect(page1Text.contains("Product")) // Repeated header row on page 2
        #expect(page0Text.contains("Apple, Red"))
        #expect(page0Text.contains("12\" Display"))
        #expect(page0Text.contains("Line 1"))
        #expect(page0Text.contains("Line 2"))
        #expect(!page0Text.contains("\"\""))
    }

    @Test func wideCSVUsesLandscapeA4AndSupportsGB18030AndTSV() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let wideCSV = """
        编号,名称,部门,地区,季度一,季度二,备注
        001,水果转换器,研发部,上海,1200,1500,核心产品
        002,剪贴板工具,效率组,北京,980,1100,桌面应用
        """
        let csvURL = fixture.root.appendingPathComponent("wide.csv")
        try #require(wideCSV.data(using: gb18030)).write(to: csvURL)

        let outputs = try await ConversionService().convert(.init(source: csvURL, format: .pdf), in: fixture.output.appendingPathComponent("wide"))
        let doc = try #require(PDFDocument(url: outputs[0]))
        let page0 = try #require(doc.page(at: 0))
        let bounds = page0.bounds(for: .mediaBox)
        #expect(bounds.width > bounds.height) // Landscape A4 for 7 columns
        let text = page0.string ?? ""
        #expect(text.contains("水果转换器"))
        #expect(text.contains("核心产品"))

        let tsvURL = fixture.root.appendingPathComponent("metrics.tsv")
        #expect(FileCategory.detect(tsvURL) == .text)
        try "Key\tValue\tPercent\nRequests\t12040\t99.5%\nErrors\t12\t0.1%".write(to: tsvURL, atomically: true, encoding: .utf8)
        let tsvOutputs = try await ConversionService().convert(.init(source: tsvURL, format: .pdf), in: fixture.output.appendingPathComponent("tsv"))
        let tsvDoc = try #require(PDFDocument(url: tsvOutputs[0]))
        let tsvText = tsvDoc.page(at: 0)?.string ?? ""
        #expect(tsvText.contains("Requests"))
        #expect(tsvText.contains("12040"))
    }

    @Test func multiFileBatchImagesCombinedPDFMergePDFAndArchive() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let img1 = try fixture.image(width: 80, height: 40)
        let img2 = fixture.root.appendingPathComponent("second.png")
        try FileManager.default.copyItem(at: img1, to: img2)

        let registry = FormatRegistry()
        let multiImageRecipes = registry.recipes(for: [img1, img2]).map(\.format)
        #expect(multiImageRecipes.contains(.pdf) && multiImageRecipes.contains(.jpg) && multiImageRecipes.contains(.zip) && !multiImageRecipes.contains(.png))

        // 1. Batch 2 PNGs -> 2 JPGs
        let batchJPGs = try await ConversionService().convert(
            .init(sources: [img1, img2], format: .jpg),
            in: fixture.output.appendingPathComponent("batch-jpg")
        )
        #expect(batchJPGs.count == 2)
        #expect(batchJPGs.allSatisfy { $0.pathExtension.lowercased() == "jpg" && FileManager.default.fileExists(atPath: $0.path) })

        // 2. Multi-image combined PDF (2 pages)
        let combinedPDF = try await ConversionService().convert(
            .init(sources: [img1, img2], format: .pdf),
            in: fixture.output.appendingPathComponent("combined-pdf")
        )
        #expect(combinedPDF.count == 1)
        #expect(PDFDocument(url: combinedPDF[0])?.pageCount == 2)

        // 3. Implicit multi-PDF merge (no .mergePDF tool required when dropping multiple PDFs)
        let pdf1 = try fixture.pdf(pages: 2)
        let pdf2 = fixture.root.appendingPathComponent("document2.pdf")
        try FileManager.default.copyItem(at: pdf1, to: pdf2)
        let mergedPDF = try await ConversionService().convert(
            .init(sources: [pdf1, pdf2], format: .pdf),
            in: fixture.output.appendingPathComponent("implicit-merge")
        )
        #expect(mergedPDF.count == 1)
        #expect(PDFDocument(url: mergedPDF[0])?.pageCount == 4)

        // 4. Multi-file ZIP archive bundles all files
        let note = fixture.root.appendingPathComponent("note.txt")
        try "hello zip".write(to: note, atomically: true, encoding: .utf8)
        let zipped = try await ConversionService().convert(
            .init(sources: [img1, note], format: .zip),
            in: fixture.output.appendingPathComponent("multi-zip")
        )
        let extracted = try await ConversionService().convert(
            .init(source: zipped[0], format: .extract),
            in: fixture.output.appendingPathComponent("multi-unzip")
        )
        let unzippedSubpaths = try FileManager.default.subpathsOfDirectory(atPath: extracted[0].path)
        #expect(unzippedSubpaths.contains(where: { $0.hasSuffix("apple.png") }))
        #expect(unzippedSubpaths.contains(where: { $0.hasSuffix("note.txt") }))
    }

    @Test func visionOCRRecognizesImageAndScannedPDF() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let width = 480, height = 140
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 38, nil)
        let attr = NSAttributedString(string: "HONEYCRISP OCR 2026", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        ctx.textPosition = CGPoint(x: 24, y: 52)
        CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        let textImage = try #require(ctx.makeImage())

        let pngURL = fixture.root.appendingPathComponent("ocr-sample.png")
        try ImageConverter.write(textImage, to: pngURL, format: .png)

        // 1. Image -> TXT via Vision OCR
        let txtFromImage = try await ConversionService().convert(
            .init(source: pngURL, format: .txt),
            in: fixture.output.appendingPathComponent("ocr-img")
        )
        let imageOCRText = try String(contentsOf: txtFromImage[0], encoding: .utf8)
        #expect(imageOCRText.uppercased().contains("HONEYCRISP"))
        #expect(imageOCRText.contains("2026"))

        // 2. Image-only scanned PDF -> TXT via Vision OCR fallback
        let scannedPDF = try await ConversionService().convert(
            .init(source: pngURL, format: .pdf),
            in: fixture.output.appendingPathComponent("scanned-pdf")
        )
        let scannedPageText = (PDFDocument(url: scannedPDF[0])?.page(at: 0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(scannedPageText.isEmpty)

        let txtFromScannedPDF = try await ConversionService().convert(
            .init(source: scannedPDF[0], format: .txt),
            in: fixture.output.appendingPathComponent("ocr-pdf")
        )
        let pdfOCRText = try String(contentsOf: txtFromScannedPDF[0], encoding: .utf8)
        #expect(pdfOCRText.uppercased().contains("HONEYCRISP"))
        #expect(pdfOCRText.contains("2026"))
    }

    @Test func imageCompressHEICRotateFlipAndStripEXIF() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let basePNG = try fixture.image(width: 120, height: 60)
        let cg = try await ImageConverter.loadImage(basePNG)

        let gpsJPG = fixture.root.appendingPathComponent("with-gps.jpg")
        let dest = try #require(CGImageDestinationCreateWithURL(gpsJPG as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let gpsProps: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.23, kCGImagePropertyGPSLongitude: 121.47]
        ]
        CGImageDestinationAddImage(dest, cg, gpsProps as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        var transformOptions = ConversionOptions()
        transformOptions.rotationDegrees = 90
        transformOptions.flipHorizontal = true
        transformOptions.stripMetadata = true
        let transformed = try await ConversionService().convert(
            .init(source: gpsJPG, format: .jpg, tool: .transformImage, options: transformOptions),
            in: fixture.output.appendingPathComponent("transformed")
        )
        let outSource = try #require(CGImageSourceCreateWithURL(transformed[0] as CFURL, nil))
        let outProps = CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any]
        #expect(outProps?[kCGImagePropertyGPSDictionary] == nil)
        let decodedTransformed = try await ImageConverter.loadImage(transformed[0])
        #expect(decodedTransformed.width == 60 && decodedTransformed.height == 120)

        var compressOptions = ConversionOptions()
        compressOptions.quality = 0.65
        compressOptions.stripMetadata = true
        let heic = try await ConversionService().convert(
            .init(source: gpsJPG, format: .heic, tool: .compressImage, options: compressOptions),
            in: fixture.output.appendingPathComponent("heic")
        )
        let decodedHEIC = try await ImageConverter.loadImage(heic[0])
        #expect(decodedHEIC.width == 120 && decodedHEIC.height == 60)
    }

    @Test func videoCompressAndAudioTrim() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let video = try fixture.video()
        var videoOptions = ConversionOptions()
        videoOptions.videoResolution = .p720
        let compressedVideo = try await ConversionService().convert(
            .init(source: video, format: .mp4, tool: .compressVideo, options: videoOptions),
            in: fixture.output.appendingPathComponent("vid-compress")
        )
        let compressedDuration = try await AVURLAsset(url: compressedVideo[0]).load(.duration).seconds
        #expect(compressedDuration > 1.0)

        let wav = try fixture.wav() // 4410 frames = 0.1s
        var trimOptions = ConversionOptions()
        trimOptions.trimStart = 0.02
        trimOptions.trimEnd = 0.07
        let trimmedFLAC = try await ConversionService().convert(
            .init(source: wav, format: .flac, tool: .trimAudio, options: trimOptions),
            in: fixture.output.appendingPathComponent("trim-flac")
        )
        let flacFile = try AVAudioFile(forReading: trimmedFLAC[0])
        #expect(flacFile.length >= 2000 && flacFile.length <= 2400)

        let trimmedWAV = try await ConversionService().convert(
            .init(source: wav, format: .wav, tool: .trimAudio, options: trimOptions),
            in: fixture.output.appendingPathComponent("trim-wav")
        )
        let wavFile = try AVAudioFile(forReading: trimmedWAV[0])
        #expect(wavFile.length >= 2000 && wavFile.length <= 2400)
    }

    @Test func pdfCompressAndPageRotateDelete() async throws {
        let fixture = try Fixture(); defer { fixture.clean() }
        let pdf = try fixture.pdf(pages: 3)

        var compressOptions = ConversionOptions()
        compressOptions.pdfCompressionDPI = 96
        compressOptions.quality = 0.6
        let compressed = try await ConversionService().convert(
            .init(source: pdf, format: .pdf, tool: .compressPDF, options: compressOptions),
            in: fixture.output.appendingPathComponent("pdf-compress")
        )
        #expect(PDFDocument(url: compressed[0])?.pageCount == 3)

        var editOptions = ConversionOptions()
        editOptions.pages = [2, 0]
        editOptions.pdfRotationDegrees = 90
        let edited = try await ConversionService().convert(
            .init(source: pdf, format: .pdf, tool: .editPDFPages, options: editOptions),
            in: fixture.output.appendingPathComponent("pdf-edit")
        )
        let editedDoc = try #require(PDFDocument(url: edited[0]))
        #expect(editedDoc.pageCount == 2)
        #expect(editedDoc.page(at: 0)?.rotation == 90)
    }

    @Test func configFilesDetectedAsTextAndConvertToPDF() async throws {
        for ext in ["json", "yaml", "yml", "xml"] {
            #expect(FileCategory.detect(URL(fileURLWithPath: "/tmp/sample.\(ext)")) == .text)
        }
        let fixture = try Fixture(); defer { fixture.clean() }
        let jsonURL = fixture.root.appendingPathComponent("config.json")
        try "{\n  \"app\": \"Honeycrisp\",\n  \"version\": 2\n}".write(to: jsonURL, atomically: true, encoding: .utf8)
        let outputs = try await ConversionService().convert(.init(source: jsonURL, format: .pdf), in: fixture.output)
        let text = PDFDocument(url: outputs[0])?.string ?? ""
        #expect(text.contains("Honeycrisp"))
    }

    @Test func highFrameRatePreservedAcrossTrimConvertCropAndCompress() async throws {
        #expect(VideoConverter.resolvedTargetFrameRate(sourceFPS: 60, requested: .original) == 60)
        #expect(VideoConverter.resolvedTargetFrameRate(sourceFPS: 60, requested: .fps30) == 30)
        #expect(VideoConverter.resolvedTargetFrameRate(sourceFPS: 30, requested: .fps60) == 30)
        #expect(VideoConverter.resolvedTargetFrameRate(sourceFPS: 120, requested: .fps60) == 60)
        #expect(VideoConverter.resolvedTargetFrameRate(sourceFPS: 0, requested: .original) == 30)

        let fixture = try Fixture(); defer { fixture.clean() }
        let source60 = try await fixture.syntheticVideo(fps: 60, seconds: 1.5, includeAudio: true, name: "source60.mov")
        let source30 = try await fixture.syntheticVideo(fps: 30, seconds: 1.2, includeAudio: true, name: "source30.mov")
        let silent60 = try await fixture.syntheticVideo(fps: 60, seconds: 1.2, includeAudio: false, name: "silent60.mov")

        func videoTrackStats(_ url: URL) async throws -> (
            fps: Float,
            minFrameDurationSeconds: Double,
            effectiveFPS: Double,
            size: CGSize,
            duration: Double,
            codec: FourCharCode
        ) {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration).seconds
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let fps = try await track.load(.nominalFrameRate)
            let minFrameDurationSeconds = try await track.load(.minFrameDuration).seconds
            let size = try await track.load(.naturalSize)
            let desc = try #require(try await track.load(.formatDescriptions).first)

            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            )
            reader.add(output)
            reader.startReading()
            var decodedFrames = 0
            while output.copyNextSampleBuffer() != nil {
                decodedFrames += 1
            }
            let effectiveFPS = duration > 0 ? Double(decodedFrames) / duration : 0
            return (fps, minFrameDurationSeconds, effectiveFPS, size, duration, CMFormatDescriptionGetMediaSubType(desc))
        }

        // 1. Trim MOV -> MOV & MOV -> MP4 preserve decoded 60 fps playback
        var trimOpts = ConversionOptions()
        trimOpts.trimStart = 0.2
        trimOpts.trimEnd = 1.0
        let trimmedMOV = try await ConversionService().convert(
            .init(source: source60, format: .mov, tool: .trimVideo, options: trimOpts),
            in: fixture.output.appendingPathComponent("trim-mov")
        )
        let trimMOVStats = try await videoTrackStats(trimmedMOV[0])
        #expect(trimMOVStats.effectiveFPS >= 58)
        #expect(trimMOVStats.minFrameDurationSeconds <= 1.0 / 58.0)
        #expect(abs(trimMOVStats.duration - 0.8) < 0.2)

        let trimmedMP4 = try await ConversionService().convert(
            .init(source: source60, format: .mp4, tool: .trimVideo, options: trimOpts),
            in: fixture.output.appendingPathComponent("trim-mp4")
        )
        let trimMP4Stats = try await videoTrackStats(trimmedMP4[0])
        #expect(trimMP4Stats.effectiveFPS >= 58)
        #expect(trimMP4Stats.minFrameDurationSeconds <= 1.0 / 58.0)
        #expect(abs(trimMP4Stats.duration - 0.8) < 0.2)

        // 2. Format convert MOV -> MP4 passthrough AND MOV -> MP4 HEVC transcode both keep >= 58 fps
        let passthroughMP4 = try await ConversionService().convert(
            .init(source: source60, format: .mp4),
            in: fixture.output.appendingPathComponent("convert-mp4")
        )
        let passStats = try await videoTrackStats(passthroughMP4[0])
        #expect(passStats.fps >= 58)

        var hevcOpts = ConversionOptions()
        hevcOpts.codec = .hevc
        let hevcMP4 = try await ConversionService().convert(
            .init(source: source60, format: .mp4, options: hevcOpts),
            in: fixture.output.appendingPathComponent("convert-hevc")
        )
        let hevcStats = try await videoTrackStats(hevcMP4[0])
        #expect(hevcStats.fps >= 58)
        #expect(hevcStats.codec == kCMVideoCodecType_HEVC)

        // 3. Crop 60 fps keeps dimensions & >= 58 fps
        var cropOpts = ConversionOptions()
        cropOpts.crop = NormalizedCrop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cropped = try await ConversionService().convert(
            .init(source: source60, format: .mp4, tool: .cropVideo, options: cropOpts),
            in: fixture.output.appendingPathComponent("crop-60")
        )
        let cropStats = try await videoTrackStats(cropped[0])
        #expect(cropStats.size.width == 160 && cropStats.size.height == 90)
        #expect(cropStats.fps >= 58)

        // 4. Compress frame-rate options: .original stays >= 58, .fps30 -> ~30, .fps24 -> ~24, 30fps + .fps60 stays <= 31
        var compOrig = ConversionOptions(); compOrig.videoFrameRate = .original
        let outOrig = try await ConversionService().convert(
            .init(source: source60, format: .mp4, tool: .compressVideo, options: compOrig),
            in: fixture.output.appendingPathComponent("comp-orig")
        )
        #expect(try await videoTrackStats(outOrig[0]).fps >= 58)

        var comp30 = ConversionOptions(); comp30.videoFrameRate = .fps30
        let out30 = try await ConversionService().convert(
            .init(source: source60, format: .mp4, tool: .compressVideo, options: comp30),
            in: fixture.output.appendingPathComponent("comp-30")
        )
        let fps30 = try await videoTrackStats(out30[0]).fps
        #expect(fps30 >= 28 && fps30 <= 32)

        var comp24 = ConversionOptions(); comp24.videoFrameRate = .fps24
        let out24 = try await ConversionService().convert(
            .init(source: source60, format: .mp4, tool: .compressVideo, options: comp24),
            in: fixture.output.appendingPathComponent("comp-24")
        )
        let fps24 = try await videoTrackStats(out24[0]).fps
        #expect(fps24 >= 22 && fps24 <= 26)

        var compNoUpsample = ConversionOptions(); compNoUpsample.videoFrameRate = .fps60
        let outNoUpsample = try await ConversionService().convert(
            .init(source: source30, format: .mp4, tool: .compressVideo, options: compNoUpsample),
            in: fixture.output.appendingPathComponent("comp-30to60")
        )
        #expect(try await videoTrackStats(outNoUpsample[0]).fps <= 31)

        // 5. Silent 60 fps video (no audio track) succeeds across trim, crop, compress and keeps >= 58 fps
        let silentTrim = try await ConversionService().convert(
            .init(source: silent60, format: .mp4, tool: .trimVideo, options: trimOpts),
            in: fixture.output.appendingPathComponent("silent-trim")
        )
        let silentTrimStats = try await videoTrackStats(silentTrim[0])
        #expect(silentTrimStats.effectiveFPS >= 58)
        #expect(silentTrimStats.minFrameDurationSeconds <= 1.0 / 58.0)

        let silentCrop = try await ConversionService().convert(
            .init(source: silent60, format: .mp4, tool: .cropVideo, options: cropOpts),
            in: fixture.output.appendingPathComponent("silent-crop")
        )
        let silentCropStats = try await videoTrackStats(silentCrop[0])
        #expect(silentCropStats.fps >= 58)

        let silentComp = try await ConversionService().convert(
            .init(source: silent60, format: .mp4, tool: .compressVideo, options: compOrig),
            in: fixture.output.appendingPathComponent("silent-comp")
        )
        let silentCompStats = try await videoTrackStats(silentComp[0])
        #expect(silentCompStats.fps >= 58)
    }
}
