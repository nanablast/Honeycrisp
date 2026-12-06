import SwiftUI
import AppKit
import AVKit
import PDFKit
import HoneycrispCore

@MainActor final class ToolModel: ObservableObject {
    let tool: FileTool
    let origin: ConversionOrigin
    @Published var preview: NSImage?
    @Published var dimensions = CGSize.zero
    @Published var width = ""
    @Published var height = ""
    @Published var lockAspect = true
    @Published var quality = 0.82
    @Published var crop = NormalizedCrop()
    @Published var aspect = "Freeform"
    @Published var duration = 0.0
    @Published var trimStart = 0.0 {
        didSet { trimPlayback?.select(start: trimStart, end: trimEnd, preview: .start) }
    }
    @Published var trimEnd = 0.0 {
        didSet { trimPlayback?.select(start: trimStart, end: trimEnd, preview: .end) }
    }
    @Published private(set) var trimPlayback: TrimPlayback?
    @Published private(set) var trimFrameInterval = 1.0 / 30
    @Published private(set) var trimThumbnails = [NSImage?](repeating: nil, count: 10)
    @Published var pages = ""
    @Published var pageCount = 0
    @Published var mergeFiles: [URL]
    @Published var loading = true
    @Published private(set) var loadFailed = false
    @Published var error: String?
    @Published var codec = VideoCodec.h264
    @Published var compressFormat: OutputFormat = .jpg
    @Published var stripMetadata = true
    @Published var rotationDegrees = 0
    @Published var flipHorizontal = false
    @Published var flipVertical = false
    @Published var trimOutputFormat: OutputFormat = .mp4
    @Published var gifFrameRate = 12
    @Published var gifMaxDimension = 720
    @Published var videoResolution: VideoResolution = .p1080
    @Published var videoFrameRate: VideoFrameRate = .original
    @Published private(set) var sourceFrameRate: Double?
    @Published var pdfCompressionDPI = 144
    var player: AVPlayer?
    var apply: ((ConversionRequest) -> Void)?
    var dismiss: (() -> Void)?
    private(set) var loadTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?

    init(tool: FileTool, origin: ConversionOrigin) {
        self.tool = tool; self.origin = origin
        mergeFiles = origin.urls.filter { $0.pathExtension.lowercased() == "pdf" }
        codec = VideoCodec(rawValue: UserDefaults.standard.string(forKey: "videoCodec") ?? "") ?? .h264
        loadTask = Task { [weak self] in await self?.load() }
    }

    var source: URL { origin.urls[0] }
    var cropPixelSize: String { "\(Int(dimensions.width * crop.width)) × \(Int(dimensions.height * crop.height)) px" }
    var sourceSize: String {
        let bytes = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
    var videoSourceSummary: String {
        var parts = [sourceSize]
        if dimensions.width > 0 && dimensions.height > 0 {
            parts.append("\(Int(dimensions.width.rounded()))×\(Int(dimensions.height.rounded()))")
        }
        if let fps = sourceFrameRate, fps.isFinite, fps > 0 {
            let rounded = fps.rounded()
            if abs(fps - rounded) < 0.05 {
                parts.append("\(Int(rounded)) fps")
            } else {
                parts.append(String(format: "%.2f fps", fps))
            }
        }
        return parts.joined(separator: " · ")
    }

    func load() async {
        do {
            switch FileCategory.detect(source) {
            case .image:
                if tool == .compressImage {
                    compressFormat = OutputFormat.matching(source) == .heic ? .heic : .jpg
                }
                let image = try await ImageConverter.loadImage(source)
                dimensions = CGSize(width: image.width, height: image.height)
                preview = NSImage(cgImage: image, size: dimensions)
            case .video:
                let asset = AVURLAsset(url: source)
                let loadedDuration = try await asset.load(.duration).seconds
                guard loadedDuration.isFinite, loadedDuration > 0 else { throw ConversionError.invalidInput("This video has no playable duration.") }
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ConversionError.invalidInput("This file has no video track.") }
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let bounds = CGRect(origin: .zero, size: size).applying(transform)
                guard bounds.width.isFinite, bounds.height.isFinite, abs(bounds.width) > 0, abs(bounds.height) > 0 else {
                    throw ConversionError.invalidInput("This video's dimensions could not be read.")
                }
                try Task.checkCancellation()
                duration = loadedDuration
                trimEnd = loadedDuration
                dimensions = CGSize(width: abs(bounds.width), height: abs(bounds.height))
                let nominalRate = (try? await track.load(.nominalFrameRate)) ?? 0
                let minFD = (try? await track.load(.minFrameDuration)) ?? .invalid
                let resolvedRate: Double?
                if nominalRate.isFinite && nominalRate > 0 {
                    resolvedRate = Double(nominalRate)
                } else if minFD.isValid && !minFD.isIndefinite && minFD.seconds.isFinite && minFD.seconds > 0 {
                    resolvedRate = 1.0 / minFD.seconds
                } else {
                    resolvedRate = nil
                }
                sourceFrameRate = resolvedRate
                if tool == .trimVideo {
                    trimOutputFormat = OutputFormat.matching(source) == .mov ? .mov : .mp4
                    if let firstDesc = (try? await track.load(.formatDescriptions))?.first {
                        let subType = CMFormatDescriptionGetMediaSubType(firstDesc)
                        if subType == kCMVideoCodecType_HEVC {
                            codec = .hevc
                        } else if subType == kCMVideoCodecType_H264 {
                            codec = .h264
                        }
                    }
                    try Task.checkCancellation()
                    let frameIntervalRate = resolvedRate ?? 30
                    trimFrameInterval = min(duration, 1.0 / max(1.0, frameIntervalRate))
                    let playback = TrimPlayback(asset: asset, duration: duration, frameInterval: trimFrameInterval)
                    trimPlayback = playback
                    player = playback.player
                    loadTrimThumbnails()
                } else {
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 720, height: 720)
                    let frame = try await generator.image(at: CMTime(seconds: min(0.3, duration / 2), preferredTimescale: 600))
                    try Task.checkCancellation()
                    preview = NSImage(cgImage: frame.image, size: dimensions)
                }
            case .audio:
                let asset = AVURLAsset(url: source)
                let loadedDuration = try await asset.load(.duration).seconds
                guard loadedDuration.isFinite, loadedDuration > 0 else {
                    throw ConversionError.invalidInput("This audio file has no playable duration.")
                }
                try Task.checkCancellation()
                duration = loadedDuration
                trimEnd = loadedDuration
                trimFrameInterval = min(duration, 0.05)
                let playback = TrimPlayback(asset: asset, duration: duration, frameInterval: trimFrameInterval)
                trimPlayback = playback
                player = playback.player
            case .pdf:
                if tool == .compressPDF {
                    quality = 0.72
                }
                guard let document = PDFDocument(url: source), !document.isLocked else { throw ConversionError.invalidInput("Unlock this PDF before editing it.") }
                pageCount = document.pageCount
                preview = document.page(at: 0)?.thumbnail(of: CGSize(width: 320, height: 320), for: .mediaBox)
            default: break
            }
            width = String(Int(dimensions.width)); height = String(Int(dimensions.height))
        } catch {
            loadFailed = true
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
        loading = false
    }

    func setWidth(_ value: String) {
        width = value
        if lockAspect, let number = Double(value), dimensions.width > 0 { height = String(Int((number * dimensions.height / dimensions.width).rounded())) }
    }

    func setTrimStart(_ value: Double) {
        guard value.isFinite, duration > 0 else { return }
        let clamped = min(max(0, value), max(0, trimEnd - trimFrameInterval))
        if trimStart != clamped { trimStart = clamped }
    }

    func setTrimEnd(_ value: Double) {
        guard value.isFinite, duration > 0 else { return }
        let clamped = min(duration, max(trimStart + trimFrameInterval, value))
        if trimEnd != clamped { trimEnd = clamped }
    }

    func resetTrim() {
        trimStart = 0; trimEnd = duration
        trimPlayback?.select(start: 0, end: duration, preview: .start)
    }

    private func loadTrimThumbnails() {
        let count = trimThumbnails.count, duration = duration, source = source
        thumbnailTask = Task { [weak self] in
            // The task exclusively owns its generator, including across awaits.
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 128, height: 80)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            for index in 0..<count {
                guard !Task.isCancelled else { return }
                let seconds = duration * (Double(index) + 0.5) / Double(count)
                if let frame = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) {
                    guard !Task.isCancelled else { return }
                    self?.trimThumbnails[index] = NSImage(cgImage: frame.image, size: CGSize(width: frame.image.width, height: frame.image.height))
                }
            }
        }
    }
    func setHeight(_ value: String) {
        height = value
        if lockAspect, let number = Double(value), dimensions.height > 0 { width = String(Int((number * dimensions.width / dimensions.height).rounded())) }
    }
    func setCropWidth(_ value: Double) {
        crop.width = value; crop.x = min(crop.x, 1 - value)
        constrainAspect(fromWidth: true)
    }
    func setCropHeight(_ value: Double) {
        crop.height = value; crop.y = min(crop.y, 1 - value)
        constrainAspect(fromWidth: false)
    }
    func constrainAspect(fromWidth: Bool = true) {
        guard aspect != "Freeform", dimensions.width > 0, dimensions.height > 0 else { return }
        let ratio: Double
        switch aspect { case "Square": ratio = 1; case "4:3": ratio = 4.0 / 3; case "16:9": ratio = 16.0 / 9; default: ratio = dimensions.width / dimensions.height }
        if fromWidth { crop.height = min(1, crop.width * dimensions.width / (ratio * dimensions.height)); crop.width = crop.height * ratio * dimensions.height / dimensions.width }
        else { crop.width = min(1, crop.height * ratio * dimensions.height / dimensions.width); crop.height = crop.width * dimensions.width / (ratio * dimensions.height) }
        crop.x = min(crop.x, 1 - crop.width); crop.y = min(crop.y, 1 - crop.height)
    }

    func addPDFs() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]; panel.allowsMultipleSelection = true
        panel.prompt = "Add PDFs"
        if panel.runModal() == .OK { mergeFiles.append(contentsOf: panel.urls) }
    }

    func submit() {
        guard !loading, !loadFailed else { return }
        error = nil
        var options = ConversionOptions()
        options.quality = quality; options.codec = codec
        var format = OutputFormat.matching(source) ?? .png
        switch tool {
        case .compressImage:
            format = compressFormat == .heic && FormatRegistry().writableImages.contains(.heic) ? .heic : .jpg
            options.stripMetadata = stripMetadata
        case .resizeImage:
            guard let w = Int(width), let h = Int(height), w > 0, h > 0, w <= 32768, h <= 32768, Int64(w) * Int64(h) <= 160_000_000 else { error = "Enter positive dimensions under 32,768 px and 160 megapixels."; return }
            options.width = w; options.height = h
            if !FormatRegistry().writableImages.contains(format) { format = .png }
        case .cropImage:
            options.crop = crop
            if !FormatRegistry().writableImages.contains(format) { format = .png }
        case .transformImage:
            options.rotationDegrees = rotationDegrees
            options.flipHorizontal = flipHorizontal
            options.flipVertical = flipVertical
            options.stripMetadata = stripMetadata
            if !FormatRegistry().writableImages.contains(format) { format = .png }
        case .trimVideo:
            guard trimStart.isFinite, trimEnd.isFinite, trimStart >= 0, trimEnd <= duration + 0.01, trimEnd > trimStart else { error = "The end must be after the start, inside the video."; return }
            options.trimStart = trimStart; options.trimEnd = trimEnd
            if trimOutputFormat == .gif {
                guard trimEnd - trimStart <= 60 else { error = "GIF export supports up to 60 seconds."; return }
                options.gifFrameRate = gifFrameRate
                options.gifMaxDimension = gifMaxDimension
            }
            format = trimOutputFormat
        case .cropVideo: options.crop = crop; format = format == .mov ? .mov : .mp4
        case .compressVideo:
            options.videoResolution = videoResolution
            options.videoFrameRate = videoFrameRate
            format = format == .mov ? .mov : .mp4
        case .trimAudio:
            guard trimStart.isFinite, trimEnd.isFinite, trimStart >= 0, trimEnd <= duration + 0.01, trimEnd > trimStart else { error = "The end must be after the start, inside the audio."; return }
            options.trimStart = trimStart; options.trimEnd = trimEnd
            let audioFormat = OutputFormat.matching(source)
            format = (audioFormat?.isAudio == true ? audioFormat : nil) ?? .m4a
        case .mergePDF:
            guard mergeFiles.count >= 2 else { error = "Add at least two PDFs to merge."; return }
            apply?(ConversionRequest(sources: mergeFiles, format: .pdf, tool: tool, options: options)); return
        case .splitPDF:
            do { options.pages = try FileUtilities.parsePages(pages, pageCount: pageCount) }
            catch { self.error = error.localizedDescription; return }
            format = .pdf
        case .compressPDF:
            options.pdfCompressionDPI = pdfCompressionDPI
            format = .pdf
        case .editPDFPages:
            do { options.pages = try FileUtilities.parsePages(pages, pageCount: pageCount) }
            catch { self.error = error.localizedDescription; return }
            options.pdfRotationDegrees = rotationDegrees
            format = .pdf
        }
        let targetSources = origin.urls.count > 1 && [.compressImage, .resizeImage, .transformImage].contains(tool) ? origin.urls : [source]
        apply?(ConversionRequest(sources: targetSources, format: format, tool: tool, options: options))
    }

    func stopPreview() {
        loadTask?.cancel(); thumbnailTask?.cancel()
        trimPlayback?.close(); player?.pause()
    }
    func close() { stopPreview(); dismiss?() }
}

struct ToolEditorView: View {
    @ObservedObject var model: ToolModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                QuietIconButton(symbol: "xmark", label: "Close") { model.close() }
                Text(model.tool.title)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity).frame(height: 26)
                    .padding(.vertical, 14)
                    .overlay { WindowDragRegion().accessibilityHidden(true) }
                Color.clear.frame(width: 26, height: 26)
            }.padding(.horizontal, 16)
            Divider().opacity(0.55)
            VStack(spacing: 15) {
                if model.loading {
                    ProgressView().controlSize(.small).frame(height: 145)
                } else if model.tool == .trimVideo, let player = model.player {
                    NativeVideoPreview(player: player, showsControls: false).frame(height: 176).clipShape(RoundedRectangle(cornerRadius: 5))
                } else if model.tool == .cropImage || model.tool == .cropVideo {
                    CropPreview(image: model.preview, dimensions: model.dimensions, crop: $model.crop, aspectLocked: model.aspect != "Freeform")
                        .frame(height: 190)
                } else if model.tool == .trimAudio {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(HoneycrispStyle.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.source.lastPathComponent)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1).truncationMode(.middle)
                            Text("Duration: \(Self.time(model.duration))")
                                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                } else if let image = model.preview {
                    Image(nsImage: image).resizable().scaledToFit().frame(height: model.tool == .mergePDF ? 85 : 150)
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                }
                controls
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.system(size: 11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("Error: \(error)")
                }
            }.padding(20)
            Divider().opacity(0.55)
            HStack {
                Text(model.origin.urls.count > 1 ? "\(model.origin.urls.count) files" : model.source.lastPathComponent)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 10)
                Button("Apply") { model.submit() }.buttonStyle(AccentButtonStyle()).keyboardShortcut(.defaultAction).disabled(model.loading || model.loadFailed)
            }.padding(.horizontal, 18).padding(.vertical, 13)
        }
        .frame(width: 354)
        .background { Backdrop(material: .popover, cornerRadius: 22) }
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.2), lineWidth: 0.7))
        .tint(HoneycrispStyle.orange)
    }

    @ViewBuilder private var controls: some View {
        switch model.tool {
        case .compressImage:
            Picker("Format", selection: $model.compressFormat) {
                Text("JPEG · Universal").tag(OutputFormat.jpg)
                if FormatRegistry().writableImages.contains(.heic) {
                    Text("HEIC · Smaller & Alpha").tag(OutputFormat.heic)
                }
            }.font(.system(size: 12))
            HStack { Text("Quality"); Spacer(); Text("\(Int(model.quality * 100))%").foregroundStyle(.secondary).monospacedDigit() }
                .font(.system(size: 12))
            Slider(value: $model.quality, in: 0.1...1).accessibilityLabel("Compression quality")
            HStack { Text("Smaller file"); Spacer(); Text("More detail") }.font(.system(size: 10)).foregroundStyle(.secondary)
            Toggle("Strip EXIF & GPS metadata", isOn: $model.stripMetadata).toggleStyle(.checkbox).font(.system(size: 12))
            if model.compressFormat == .jpg {
                Text("JPEG flattens transparent areas to white.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            Label("Original: \(model.sourceSize)", systemImage: "doc").font(.system(size: 11)).foregroundStyle(.secondary)
        case .resizeImage:
            HStack(spacing: 12) {
                dimensionField("Width", text: Binding(get: { model.width }, set: { model.setWidth($0) }))
                Image(systemName: "multiply").font(.system(size: 10)).foregroundStyle(.secondary).padding(.top, 19)
                dimensionField("Height", text: Binding(get: { model.height }, set: { model.setHeight($0) }))
            }
            Toggle("Keep aspect ratio", isOn: $model.lockAspect).toggleStyle(.checkbox).font(.system(size: 12))
            Text("Original: \(Int(model.dimensions.width)) × \(Int(model.dimensions.height)) px").font(.system(size: 11)).foregroundStyle(.secondary)
        case .cropImage, .cropVideo:
            HStack {
                Text("Aspect ratio").font(.system(size: 12))
                Picker("Aspect ratio", selection: $model.aspect) {
                    ForEach(["Freeform", "Original", "Square", "4:3", "16:9"], id: \.self) { Text($0).tag($0) }
                }.labelsHidden().onChange(of: model.aspect) { _, _ in model.constrainAspect() }
            }
            HStack {
                Button("Reset") { model.crop = NormalizedCrop(); model.aspect = "Freeform" }.controlSize(.small)
                Spacer(); Text(model.cropPixelSize).font(.system(size: 11)).monospacedDigit()
            }
            cropSlider("Width", value: Binding(get: { model.crop.width }, set: { model.setCropWidth($0) }))
            cropSlider("Height", value: Binding(get: { model.crop.height }, set: { model.setCropHeight($0) }))
            Text("Drag the selection to move it.").font(.system(size: 10)).foregroundStyle(.secondary)
        case .transformImage:
            Picker("Rotate", selection: $model.rotationDegrees) {
                Text("None").tag(0)
                Text("90° CW").tag(90)
                Text("180°").tag(180)
                Text("270° CW").tag(270)
            }.font(.system(size: 12))
            HStack(spacing: 16) {
                Toggle("Flip horizontal", isOn: $model.flipHorizontal).toggleStyle(.checkbox).font(.system(size: 12))
                Toggle("Flip vertical", isOn: $model.flipVertical).toggleStyle(.checkbox).font(.system(size: 12))
            }
            Toggle("Strip EXIF & GPS metadata", isOn: $model.stripMetadata).toggleStyle(.checkbox).font(.system(size: 12))
        case .trimVideo:
            if let playback = model.trimPlayback { TrimControls(model: model, playback: playback) }
            Picker("Export", selection: $model.trimOutputFormat) {
                Text("MP4").tag(OutputFormat.mp4)
                Text("MOV").tag(OutputFormat.mov)
                Text("GIF").tag(OutputFormat.gif)
            }.font(.system(size: 12))
            if model.trimOutputFormat == .gif {
                HStack(spacing: 12) {
                    Picker("FPS", selection: $model.gifFrameRate) {
                        Text("10 fps").tag(10)
                        Text("12 fps").tag(12)
                        Text("15 fps").tag(15)
                        Text("24 fps").tag(24)
                    }
                    Picker("Size", selection: $model.gifMaxDimension) {
                        Text("480p").tag(480)
                        Text("720p").tag(720)
                        Text("1080p").tag(1080)
                    }
                }.font(.system(size: 12))
            } else {
                Picker("Codec", selection: $model.codec) { Text("H.264").tag(VideoCodec.h264); Text("HEVC").tag(VideoCodec.hevc) }
                    .font(.system(size: 12))
            }
            Label("Original: \(model.videoSourceSummary)", systemImage: "film").font(.system(size: 11)).foregroundStyle(.secondary)
        case .compressVideo:
            Picker("Resolution", selection: $model.videoResolution) {
                Text("Keep original").tag(VideoResolution.original)
                Text("1080p HD").tag(VideoResolution.p1080)
                Text("720p Compact").tag(VideoResolution.p720)
            }.font(.system(size: 12))
            Picker("Frame Rate", selection: $model.videoFrameRate) {
                ForEach(VideoFrameRate.allCases, id: \.self) { rate in
                    Text(rate.label).tag(rate)
                }
            }.font(.system(size: 12))
            Picker("Codec", selection: $model.codec) { Text("H.264").tag(VideoCodec.h264); Text("HEVC").tag(VideoCodec.hevc) }
                .font(.system(size: 12))
            Label("Original: \(model.videoSourceSummary)", systemImage: "film").font(.system(size: 11)).foregroundStyle(.secondary)
        case .trimAudio:
            if let playback = model.trimPlayback { TrimControls(model: model, playback: playback) }
        case .splitPDF:
            HStack { Text("Pages"); Spacer(); Text("\(model.pageCount) total").foregroundStyle(.secondary) }.font(.system(size: 12))
            TextField("All pages, or 1, 3-5", text: $model.pages).textFieldStyle(.roundedBorder).accessibilityLabel("Pages to split")
            Text("Creates a separate PDF for each selected page. Leave empty to split every page.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .compressPDF:
            Picker("Resolution", selection: $model.pdfCompressionDPI) {
                Text("96 DPI · Smallest").tag(96)
                Text("144 DPI · Balanced").tag(144)
                Text("200 DPI · Sharp").tag(200)
            }.font(.system(size: 12))
            HStack { Text("Quality"); Spacer(); Text("\(Int(model.quality * 100))%").foregroundStyle(.secondary).monospacedDigit() }
                .font(.system(size: 12))
            Slider(value: $model.quality, in: 0.2...0.95).accessibilityLabel("PDF image quality")
            Label("\(model.pageCount) page(s) · \(model.sourceSize)", systemImage: "doc.richtext").font(.system(size: 11)).foregroundStyle(.secondary)
        case .editPDFPages:
            HStack { Text("Keep pages"); Spacer(); Text("\(model.pageCount) total").foregroundStyle(.secondary) }.font(.system(size: 12))
            TextField("All pages, or 1, 3-5", text: $model.pages).textFieldStyle(.roundedBorder).accessibilityLabel("Pages to keep")
            Picker("Rotate", selection: $model.rotationDegrees) {
                Text("No rotation").tag(0)
                Text("90° CW").tag(90)
                Text("180°").tag(180)
                Text("270° CW").tag(270)
            }.font(.system(size: 12))
            Text("Only listed pages are kept, in order. Leave blank to keep all pages.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .mergePDF:
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Array(model.mergeFiles.enumerated()), id: \.offset) { index, url in
                        HStack(spacing: 6) {
                            Text("\(index + 1)").font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 12)
                            Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                            Text(url.lastPathComponent).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 2)
                            Button { if index > 0 { model.mergeFiles.swapAt(index, index - 1) } } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).disabled(index == 0).help("Move up").accessibilityLabel("Move \(url.lastPathComponent) up")
                            Button { model.mergeFiles.remove(at: index) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).help("Remove").accessibilityLabel("Remove \(url.lastPathComponent)")
                        }.padding(.vertical, 3)
                    }
                }
            }.frame(height: min(120, CGFloat(max(2, model.mergeFiles.count)) * 31))
            Button("Add PDFs…", systemImage: "plus") { model.addPDFs() }.controlSize(.small)
            Text("Pages follow the file order above.").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func dimensionField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack { TextField(title, text: text).textFieldStyle(.roundedBorder).accessibilityLabel("\(title) in pixels"); Text("px").font(.system(size: 11)).foregroundStyle(.secondary) }
        }
    }
    private func cropSlider(_ title: String, value: Binding<Double>) -> some View {
        HStack(spacing: 9) {
            Text(title).font(.system(size: 11)).frame(width: 39, alignment: .leading)
            Slider(value: value, in: 0.05...1).accessibilityLabel("Crop \(title.lowercased())")
            Text("\(Int(value.wrappedValue * 100))%").font(.system(size: 10)).monospacedDigit().frame(width: 31, alignment: .trailing)
        }
    }
    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "—" }
        return String(format: "%d:%05.2f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }
}

struct CropPreview: View {
    var image: NSImage?
    var dimensions: CGSize
    @Binding var crop: NormalizedCrop
    var aspectLocked: Bool
    @State private var dragOrigin: NormalizedCrop?
    @State private var resizeOrigin: NormalizedCrop?

    var body: some View {
        GeometryReader { geometry in
            let ratio = dimensions.height > 0 ? dimensions.width / dimensions.height : 1
            let width = min(geometry.size.width, geometry.size.height * ratio)
            let height = width / max(0.001, ratio)
            ZStack(alignment: .topLeading) {
                if let image { Image(nsImage: image).resizable().frame(width: width, height: height) }
                Path { path in
                    path.addRect(CGRect(x: 0, y: 0, width: width, height: height))
                    path.addRect(CGRect(x: crop.x * width, y: crop.y * height, width: crop.width * width, height: crop.height * height))
                }.fill(.black.opacity(0.45), style: FillStyle(eoFill: true)).allowsHitTesting(false)
                Rectangle().fill(.clear).border(.white, width: 1.5)
                    .overlay {
                        Path { path in
                            for fraction in [1.0 / 3, 2.0 / 3] {
                                path.move(to: CGPoint(x: crop.width * width * fraction, y: 0)); path.addLine(to: CGPoint(x: crop.width * width * fraction, y: crop.height * height))
                                path.move(to: CGPoint(x: 0, y: crop.height * height * fraction)); path.addLine(to: CGPoint(x: crop.width * width, y: crop.height * height * fraction))
                            }
                        }.stroke(.white.opacity(0.4), lineWidth: 0.5)
                    }
                    .frame(width: crop.width * width, height: crop.height * height)
                    .contentShape(Rectangle())
                    .offset(x: crop.x * width, y: crop.y * height)
                    .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                        if dragOrigin == nil { dragOrigin = crop }
                        if let start = dragOrigin {
                            crop.x = min(max(0, start.x + value.translation.width / width), 1 - crop.width)
                            crop.y = min(max(0, start.y + value.translation.height / height), 1 - crop.height)
                        }
                    }.onEnded { _ in dragOrigin = nil })
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 21, height: 21).background(.white, in: RoundedRectangle(cornerRadius: 4))
                    .offset(x: (crop.x + crop.width) * width - 21, y: (crop.y + crop.height) * height - 21)
                    .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                        if resizeOrigin == nil { resizeOrigin = crop }
                        if let start = resizeOrigin {
                            crop.width = min(1 - crop.x, max(0.05, start.width + value.translation.width / width))
                            if aspectLocked {
                                crop.height = min(1 - crop.y, crop.width * start.height / start.width)
                                crop.width = crop.height * start.width / start.height
                            } else { crop.height = min(1 - crop.y, max(0.05, start.height + value.translation.height / height)) }
                        }
                    }.onEnded { _ in resizeOrigin = nil })
                    .accessibilityLabel("Resize crop; width and height sliders are also available")
            }
            .frame(width: width, height: height)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            .accessibilityElement(children: .ignore).accessibilityLabel("Crop preview")
        }
    }
}
