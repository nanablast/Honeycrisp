import SwiftUI
import HoneycrispCore

enum RingAction: Identifiable, Equatable {
    case format(OutputFormat)
    case tool(FileTool)
    var id: String { switch self { case .format(let f): "format-\(f.rawValue)"; case .tool(let t): "tool-\(t.rawValue)" } }
    var label: String { switch self { case .format(let f): f.label; case .tool(let t): t.label.uppercased() } }
    var symbol: String? { switch self { case .format(let f): f == .extract ? "archivebox" : nil; case .tool(let t): t.symbol } }
    var accessibilityLabel: String { switch self { case .format(let f): f == .extract ? "Extract archive" : "Convert to \(f.label)"; case .tool(let t): t.title } }
}

@MainActor final class RingModel: ObservableObject {
    @Published var sources: [URL] = []
    var source: URL? { sources.first }
    @Published var actions: [RingAction] = []
    @Published var selectedIndex: Int?
    @Published var toolsMode = false
    @Published var isVisible = false
    @Published var keyboardMode = false
    var apply: ((RingAction) -> Void)?
    var cancel: (() -> Void)?
    private let registry = FormatRegistry()

    func configure(source: URL, tools: Bool, keyboard: Bool = false, apply: @escaping (RingAction) -> Void) {
        configure(sources: [source], tools: tools, keyboard: keyboard, apply: apply)
    }

    func configure(sources: [URL], tools: Bool, keyboard: Bool = false, apply: @escaping (RingAction) -> Void) {
        self.sources = sources
        self.apply = apply
        keyboardMode = keyboard
        updateMode(tools)
        if keyboard { selectedIndex = actions.isEmpty ? nil : 0 }
        isVisible = true
    }

    func updateMode(_ tools: Bool) {
        guard !sources.isEmpty else { return }
        toolsMode = tools
        actions = tools ? registry.tools(for: sources).map(RingAction.tool) : registry.recipes(for: sources).map { .format($0.format) }
        selectedIndex = keyboardMode && !actions.isEmpty ? 0 : nil
    }

    func hover(_ point: CGPoint, center: CGPoint = CGPoint(x: 156, y: 156)) {
        selectedIndex = RingGeometry(center: center, count: actions.count).index(at: point)
    }

    func moveSelection(_ delta: Int) {
        guard !actions.isEmpty else { return }
        selectedIndex = ((selectedIndex ?? (delta > 0 ? -1 : 0)) + delta + actions.count) % actions.count
    }

    func activateSelection() {
        guard let index = selectedIndex, actions.indices.contains(index) else { return }
        let action = actions[index]
        isVisible = false
        apply?(action)
    }
}

/// Rounded annular sector. Rounding follows both radii instead of rounding a pie wedge.
struct PetalShape: Shape {
    var index: Int
    var count: Int
    var outerRadius: CGFloat = 140
    var innerRadius: CGFloat = 54

    func path(in rect: CGRect) -> Path {
        guard count > 0 else { return Path() }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let step = 2 * Double.pi / Double(count)
        let middle = -Double.pi / 2 + Double(index) * step
        let gap = min(0.04, step * 0.06)
        let start = middle - step / 2 + gap
        let end = middle + step / 2 - gap
        let corner: CGFloat = min(12, (outerRadius - innerRadius) * 0.16)
        let outerInset = Double(corner / outerRadius)
        let innerInset = Double(corner / innerRadius)
        func point(_ angle: Double, _ radius: CGFloat) -> CGPoint { CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius) }
        var path = Path()
        path.move(to: point(start + outerInset, outerRadius))
        path.addArc(center: center, radius: outerRadius, startAngle: .radians(start + outerInset), endAngle: .radians(end - outerInset), clockwise: false)
        path.addQuadCurve(to: point(end, outerRadius - corner), control: point(end, outerRadius))
        path.addLine(to: point(end, innerRadius + corner))
        path.addQuadCurve(to: point(end - innerInset, innerRadius), control: point(end, innerRadius))
        path.addArc(center: center, radius: innerRadius, startAngle: .radians(end - innerInset), endAngle: .radians(start + innerInset), clockwise: true)
        path.addQuadCurve(to: point(start, innerRadius + corner), control: point(start, innerRadius))
        path.addLine(to: point(start, outerRadius - corner))
        path.addQuadCurve(to: point(start + outerInset, outerRadius), control: point(start, outerRadius))
        path.closeSubpath()
        return path
    }
}

struct RingView: View {
    @ObservedObject var model: RingModel
    var showSource = true
    var sourceImage: NSImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            if model.actions.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "wand.and.stars").font(.system(size: 23)).foregroundStyle(.secondary)
                    Text("No tools for this file").font(.system(size: 13, weight: .medium))
                    Text("Release Option to convert").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(23)
                .background { Backdrop(cornerRadius: 22) }
            } else {
                // This is a live material ring; its center and everything outside it are clear.
                Backdrop(material: .popover)
                    .mask {
                        Circle().stroke(lineWidth: 94).frame(width: 194, height: 194)
                    }
                    .frame(width: 292, height: 292)
                ForEach(Array(model.actions.enumerated()), id: \.element.id) { index, action in
                    let selected = model.selectedIndex == index
                    let shape = PetalShape(index: index, count: model.actions.count)
                    let label = RingGeometry(center: CGPoint(x: 156, y: 156), count: model.actions.count).labelPoint(at: index)
                    ZStack {
                        shape.fill(selected ? AnyShapeStyle(HoneycrispStyle.accent) : AnyShapeStyle(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.62 : 0.54)))
                        shape.strokeBorderCompat(color: selected ? .white.opacity(0.35) : .white.opacity(colorScheme == .dark ? 0.12 : 0.35))
                        VStack(spacing: 5) {
                            if let symbol = action.symbol { Image(systemName: symbol).font(.system(size: 19, weight: .medium)) }
                            Text(action.label).font(.system(size: action.symbol == nil ? 13 : 9, weight: .semibold))
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(width: model.actions.count > 6 ? 64 : 82)
                        .position(label)
                    }
                    .contentShape(shape)
                    .onTapGesture { model.selectedIndex = index; model.activateSelection() }
                    .onHover { entered in if entered { model.selectedIndex = index } }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(action.accessibilityLabel)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityValue(selected ? "Selected" : "")
                    .accessibilityAction { model.selectedIndex = index; model.activateSelection() }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: selected)
                }
                if showSource, let source = model.source {
                    VStack(spacing: 4) {
                        Image(nsImage: sourceImage ?? NSWorkspace.shared.icon(forFile: source.path))
                            .resizable().scaledToFit().frame(width: 55, height: 57)
                            .shadow(color: .black.opacity(0.16), radius: 3, y: 2)
                        if let index = model.selectedIndex, model.actions.indices.contains(index) {
                            Text(model.actions[index].label)
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 10).padding(.vertical, 3)
                                .background(.regularMaterial, in: Capsule())
                        } else {
                            let title = model.sources.count > 1 ? "\(model.sources.count) files" : source.lastPathComponent
                            Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 88)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(width: 312, height: 312)
        .scaleEffect(model.isVisible ? 1 : 0.82)
        .opacity(model.isVisible ? 1 : 0)
        .animation(reduceMotion ? .linear(duration: 0.08) : HoneycrispStyle.spring, value: model.isVisible)
    }
}

private extension Shape {
    func strokeBorderCompat(color: Color) -> some View { stroke(color, lineWidth: 0.6) }
}
