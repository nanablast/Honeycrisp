import Testing
import Foundation
import CoreGraphics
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
}
