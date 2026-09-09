import SwiftUI
import AppKit

enum HoneycrispStyle {
    static let red = Color(red: 0.96, green: 0.23, blue: 0.24)
    static let orange = Color(red: 1, green: 0.40, blue: 0.12)
    static let accent = LinearGradient(colors: [orange, red], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let spring = Animation.spring(response: 0.26, dampingFraction: 0.78)
}

struct Backdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var cornerRadius: CGFloat = 0
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = cornerRadius > 0
    }
}

struct AccentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 15).padding(.vertical, 7)
            .background(HoneycrispStyle.accent, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct QuietIconButton: View {
    let symbol: String
    let label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 12, weight: .medium)).frame(width: 26, height: 26) }
            .buttonStyle(.plain)
            .background(.primary.opacity(0.055), in: Circle())
            .help(label).accessibilityLabel(label)
    }
}
