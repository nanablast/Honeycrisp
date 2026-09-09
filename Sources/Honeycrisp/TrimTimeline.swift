import SwiftUI
import AppKit

struct TrimControls: View {
    @ObservedObject var model: ToolModel
    @ObservedObject var playback: TrimPlayback

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                timeField("Start", value: Binding(get: { model.trimStart }, set: { model.setTrimStart($0) }))
                Spacer(minLength: 4)
                Text("\(ToolEditorView.time(model.trimEnd - model.trimStart)) selected")
                    .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 4)
                timeField("End", value: Binding(get: { model.trimEnd }, set: { model.setTrimEnd($0) }))
            }
            TrimTimeline(
                start: Binding(get: { model.trimStart }, set: { model.setTrimStart($0) }),
                end: Binding(get: { model.trimEnd }, set: { model.setTrimEnd($0) }),
                duration: model.duration, step: model.trimFrameInterval,
                playhead: playback.currentTime, thumbnails: model.trimThumbnails,
                scrub: { playback.scrub(to: $0) }
            )
            HStack(spacing: 8) {
                Button { playback.togglePlayback() } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .semibold)).frame(width: 28, height: 26)
                }
                .buttonStyle(.plain)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .keyboardShortcut(.space, modifiers: [])
                .accessibilityLabel(playback.isPlaying ? "Pause preview" : "Play selection")
                .help("Preview the selected clip (Space)")
                Text("\(ToolEditorView.time(max(0, playback.currentTime - model.trimStart))) / \(ToolEditorView.time(model.trimEnd - model.trimStart))")
                    .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Reset") { model.resetTrim() }.controlSize(.small)
            }
        }
    }

    private func timeField(_ title: String, value: Binding<Double>) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, value: value, format: .number.precision(.fractionLength(2)))
                .textFieldStyle(.plain).monospacedDigit().frame(width: 47)
                .accessibilityLabel("\(title) time in seconds")
                .help("\(title) time in seconds")
        }.font(.system(size: 11))
    }
}

/// One filmstrip with two independent handles; the inner edges mark the cut.
struct TrimTimeline: View {
    @Binding var start: Double
    @Binding var end: Double
    let duration: Double
    let step: Double
    let playhead: Double
    let thumbnails: [NSImage?]
    var scrub: (Double) -> Void
    @State private var startDrag: Double?
    @State private var endDrag: Double?
    private let handleWidth: CGFloat = 12

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - handleWidth * 2)
            let left = handleWidth + width * fraction(start)
            let right = handleWidth + width * fraction(end)
            ZStack(alignment: .leading) {
                filmstrip(width: width)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(.black.opacity(0.55)).frame(width: width * fraction(start))
                    }
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(.black.opacity(0.55)).frame(width: width * (1 - fraction(end)))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .offset(x: handleWidth)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trimTimeline"))
                        .onChanged { value in scrub(Double((value.location.x - handleWidth) / width) * duration) })
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(HoneycrispStyle.orange, lineWidth: 2)
                    .frame(width: max(handleWidth * 2, right - left + handleWidth * 2), height: 46)
                    .offset(x: left - handleWidth).allowsHitTesting(false)
                Rectangle().fill(.white).frame(width: 1.5, height: 38)
                    .shadow(color: .black.opacity(0.7), radius: 1)
                    .offset(x: handleWidth + width * fraction(min(max(playhead, start), end)))
                    .allowsHitTesting(false)
                handle("Start", value: $start, dragOrigin: $startDrag, width: width)
                    .position(x: left - handleWidth / 2, y: 25)
                handle("End", value: $end, dragOrigin: $endDrag, width: width)
                    .position(x: right + handleWidth / 2, y: 25)
            }
            .frame(width: geometry.size.width, height: 50, alignment: .leading)
            .coordinateSpace(name: "trimTimeline")
        }
        .frame(height: 50)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selected video range")
        .help("Drag the ends to trim. Drag inside the strip to preview.")
    }

    private func filmstrip(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<max(1, thumbnails.count), id: \.self) { index in
                ZStack {
                    Rectangle().fill(.primary.opacity(0.1))
                    if thumbnails.indices.contains(index), let image = thumbnails[index] {
                        Image(nsImage: image).resizable().scaledToFill()
                    }
                }
                .frame(width: width / CGFloat(max(1, thumbnails.count)), height: 42).clipped()
            }
        }.frame(width: width, height: 42).accessibilityHidden(true)
    }

    private func handle(_ label: String, value: Binding<Double>, dragOrigin: Binding<Double?>, width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(HoneycrispStyle.orange)
            .frame(width: handleWidth, height: 46)
            .overlay { Capsule().fill(.white.opacity(0.95)).frame(width: 2, height: 18) }
            .frame(width: 14, height: 50).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trimTimeline")).onChanged { gesture in
                if dragOrigin.wrappedValue == nil { dragOrigin.wrappedValue = value.wrappedValue }
                value.wrappedValue = (dragOrigin.wrappedValue ?? value.wrappedValue) + Double(gesture.translation.width / width) * duration
            }.onEnded { _ in dragOrigin.wrappedValue = nil })
            .focusable()
            .onKeyPress(.leftArrow) { value.wrappedValue -= step; return .handled }
            .onKeyPress(.rightArrow) { value.wrappedValue += step; return .handled }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(label) trim handle")
            .accessibilityValue(ToolEditorView.time(value.wrappedValue))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: value.wrappedValue += step
                case .decrement: value.wrappedValue -= step
                @unknown default: break
                }
            }
    }

    private func fraction(_ seconds: Double) -> Double {
        guard duration.isFinite, duration > 0, seconds.isFinite else { return 0 }
        return min(1, max(0, seconds / duration))
    }
}
