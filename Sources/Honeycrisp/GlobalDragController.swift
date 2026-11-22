import AppKit
import SwiftUI
import HoneycrispCore

@MainActor final class GlobalDragController {
    let ring = RingModel()
    private weak var appModel: AppModel?
    private var panel: FloatingPanel?
    private var monitor: Any?
    private var timer: Timer?
    private var pendingHideWorkItem: DispatchWorkItem?
    private var mouseWasDown = false
    private var mouseDownPoint = CGPoint.zero
    private var initialPasteboardChange = 0
    private var presentedURLs: [URL] = []
    private var handlingDrop = false
    var onAction: ((RingAction, ConversionOrigin) -> Void)?
    var isPolling: Bool { timer != nil }

    init(model: AppModel) { appModel = model }

    func start() {
        guard monitor == nil else { return }
        // Mouse-only observation does not capture typed keys or replace Finder shortcuts.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let eventType = event.type
            MainActor.assumeIsolated {
                self?.handleGlobalMouseEvent(type: eventType)
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        cancelPendingHide()
        stopPolling()
        mouseWasDown = false
        hide()
    }

    func handleGlobalMouseEvent(
        type: NSEvent.EventType,
        leftMouseDown: Bool = (NSEvent.pressedMouseButtons & 1 != 0)
    ) {
        switch type {
        case .leftMouseDown:
            if appModel?.paused == true { return }
            cancelPendingHide()
            beginMouseSequence()
            startPolling()
            tick(leftMouseDown: leftMouseDown)
        case .leftMouseDragged:
            if leftMouseDown {
                cancelPendingHide()
                startPolling()
            }
            tick(leftMouseDown: leftMouseDown)
        case .leftMouseUp:
            tick(leftMouseDown: leftMouseDown)
        default:
            break
        }
    }

    private func startPolling() {
        guard timer == nil else { return }
        // Poll only while the left mouse button is down so AppKit's drag loop can still reflect Shift/Option changes.
        let timer = Timer(timeInterval: 0.035, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func cancelPendingHide() {
        pendingHideWorkItem?.cancel()
        pendingHideWorkItem = nil
    }

    private func beginMouseSequence() {
        guard presentedURLs.isEmpty else { return }
        mouseWasDown = true
        mouseDownPoint = NSEvent.mouseLocation
        initialPasteboardChange = NSPasteboard(name: .drag).changeCount
    }

    private func tick(leftMouseDown: Bool = (NSEvent.pressedMouseButtons & 1 != 0)) {
        guard !handlingDrop else { return }
        if !leftMouseDown {
            stopPolling()
            if mouseWasDown {
                mouseWasDown = false
                cancelPendingHide()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingHideWorkItem = nil
                    if NSEvent.pressedMouseButtons & 1 == 0 { self.hide() }
                }
                pendingHideWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: workItem)
            }
            return
        }
        cancelPendingHide()
        if !mouseWasDown { beginMouseSequence() }
        startPolling()
        guard let appModel, !appModel.paused, !appModel.busy else { hide(); return }
        // Do not intercept drags within Honeycrisp's own file chooser or tools.
        guard !NSApp.isActive || panel?.isVisible == true else { return }
        let flags = NSEvent.modifierFlags
        guard flags.contains(.shift) else { if panel?.isVisible == true { hide() }; return }
        let pointer = NSEvent.mouseLocation
        guard hypot(pointer.x - mouseDownPoint.x, pointer.y - mouseDownPoint.y) > 5 else { return }
        let pasteboard = NSPasteboard(name: .drag)
        guard pasteboard.changeCount != initialPasteboardChange || !presentedURLs.isEmpty else { return }
        if presentedURLs.isEmpty {
            let urls = FilePasteboard.urls(from: pasteboard)
            guard !urls.isEmpty, urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return }
            present(urls, at: pointer, tools: flags.contains(.option))
        }
        updateSelection(at: pointer, flags: flags)
    }

    private func present(_ urls: [URL], at pointer: CGPoint, tools: Bool) {
        guard !urls.isEmpty else { return }
        presentedURLs = urls
        let panel = self.panel ?? makePanel()
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let center = CGPoint(x: min(max(pointer.x, visible.minX + 158), visible.maxX - 158), y: min(max(pointer.y, visible.minY + 158), visible.maxY - 158))
        panel.setFrame(CGRect(x: center.x - 156, y: center.y - 156, width: 312, height: 312), display: false)
        let origin = ConversionOrigin(urls: urls, screenPoint: center)
        ring.configure(sources: urls, tools: tools) { [weak self] action in
            guard let self else { return }
            self.handlingDrop = true
            self.hide()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                self.handlingDrop = false
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self.stopPolling()
                }
                self.onAction?(action, origin)
            }
        }
        NSApp.unhideWithoutActivation()
        panel.orderFrontRegardless()
    }

    private func makePanel() -> FloatingPanel {
        let panel = FloatingPanel(contentRect: CGRect(x: 0, y: 0, width: 312, height: 312), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        let host = RingDropHostingView(model: ring)
        host.onUpdate = { [weak self] info in
            self?.updateSelection(at: NSEvent.mouseLocation, flags: NSEvent.modifierFlags)
            return !FilePasteboard.urls(from: info.draggingPasteboard).isEmpty ? .copy : []
        }
        host.onDrop = { [weak self] info in
            guard let self else { return false }
            guard NSEvent.modifierFlags.contains(.shift), !self.presentedURLs.isEmpty,
                  FilePasteboard.urls(from: info.draggingPasteboard) == self.presentedURLs else { return false }
            self.updateSelection(at: NSEvent.mouseLocation, flags: NSEvent.modifierFlags)
            guard self.ring.selectedIndex != nil else { self.hide(); return false }
            self.ring.activateSelection()
            return true
        }
        panel.contentView = host
        self.panel = panel
        return panel
    }

    private func updateSelection(at point: CGPoint, flags: NSEvent.ModifierFlags) {
        guard let panel, panel.isVisible else { return }
        if ring.toolsMode != flags.contains(.option) { ring.updateMode(flags.contains(.option)) }
        ring.hover(CGPoint(x: point.x - panel.frame.minX, y: panel.frame.maxY - point.y))
    }

    func hide() {
        ring.isVisible = false
        panel?.orderOut(nil)
        presentedURLs = []
    }
}

@MainActor final class RingDropHostingView: NSHostingView<RingView> {
    var onUpdate: ((any NSDraggingInfo) -> NSDragOperation)?
    var onDrop: ((any NSDraggingInfo) -> Bool)?
    init(model: RingModel) {
        super.init(rootView: RingView(model: model, showSource: false))
        registerForDraggedTypes([.fileURL])
    }
    required init(rootView: RingView) { super.init(rootView: rootView) }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { onUpdate?(sender) ?? [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { onUpdate?(sender) ?? [] }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { onDrop?(sender) ?? false }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
}
