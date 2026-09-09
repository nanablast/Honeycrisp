import AppKit
import SwiftUI

@MainActor final class FloatingPanel: NSPanel {
    var acceptsKeyboard = false
    override var canBecomeKey: Bool { acceptsKeyboard }
    override var canBecomeMain: Bool { false }

    convenience init(keyboard: Bool) {
        self.init(contentRect: .zero, styleMask: keyboard ? [.borderless] : [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        acceptsKeyboard = keyboard
        backgroundColor = .clear; isOpaque = false; hasShadow = true
        level = .floating; hidesOnDeactivate = false; isReleasedWhenClosed = false
        // AppKit background dragging intercepts SwiftUI gestures in the content.
        // Window movement is handled explicitly by WindowDragRegion in the header.
        isMovableByWindowBackground = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }
}

/// Place only over a header's title and empty space, never over its buttons.
struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
    func updateNSView(_ view: WindowDragView, context: Context) {}
}

@MainActor final class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
