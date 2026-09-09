import AppKit
import SwiftUI
import Combine
import HoneycrispCore

@main
enum HoneycrispApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()
    func applicationDidFinishLaunching(_ notification: Notification) { controller.start() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        controller.openFiles(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }
    func application(_ application: NSApplication, open urls: [URL]) { controller.openFiles(urls) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if controller.model.busy {
            let alert = NSAlert(); alert.messageText = "A conversion is still running."
            alert.informativeText = "Quit and cancel it, or keep Honeycrisp open until it finishes."
            alert.addButton(withTitle: "Keep Converting"); alert.addButton(withTitle: "Quit")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        if controller.model.unsavedCount > 0 {
            let alert = NSAlert(); alert.messageText = "Save your converted files?"
            alert.informativeText = "\(controller.model.unsavedCount) converted file(s) still need a save location."
            alert.addButton(withTitle: "Save Files…"); alert.addButton(withTitle: "Quit Without Saving"); alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                Task { @MainActor in
                    let saved = await controller.model.saveAllResults()
                    sender.reply(toApplicationShouldTerminate: saved)
                }
                return .terminateLater
            case .alertSecondButtonReturn: break
            default: return .terminateCancel
            }
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { controller.stop() }
}

@MainActor final class AppController: NSObject, NSMenuItemValidation {
    let model = AppModel()
    private lazy var globalDrag = GlobalDragController(model: model)
    private let notifications = CompletionNotifications()
    private var nativeRingPanel: FloatingPanel?
    private let nativeRing = RingModel()
    private var toolPanel: FloatingPanel?
    private var toolModel: ToolModel?
    private var toolObservation: AnyCancellable?
    private var jobPanel: FloatingPanel?
    private var jobModel: JobModel?
    private var jobObservation: AnyCancellable?
    private var statusItem: NSStatusItem?
    private var localMonitor: Any?
    private var started = false

    func start() {
        guard !started else { return }; started = true
        buildMainMenu()
        notifications.start()
        model.showJob = { [weak self] job, point in self?.showProgress(job, at: point) }
        model.conversionCompleted = { [weak self] record in
            Task { @MainActor in await self?.notifications.send(record) }
        }
        model.historyChanged = { [weak self] in self?.rebuildStatusMenu() }
        globalDrag.onAction = { [weak self] action, origin in self?.perform(action, origin: origin) }
        globalDrag.start()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.button?.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Honeycrisp")
        statusItem?.button?.toolTip = "Honeycrisp — hold Shift and drag a file"
        rebuildStatusMenu()
        installKeyboardMonitor()
    }

    func chooseFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose a file to convert"; panel.prompt = "Choose"
        panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { openFiles(panel.urls) }
    }

    func openFiles(_ urls: [URL]) {
        if !started { start() }
        guard urls.count == 1, let source = urls.first else {
            let alert = NSAlert(); alert.messageText = "Choose one file at a time."
            alert.informativeText = "For PDF merging, choose one PDF and use the Merge tool to add more."
            alert.runModal(); return
        }
        guard !model.busy else { return }
        nativeRingPanel?.close()
        let point = NSEvent.mouseLocation
        let origin = ConversionOrigin(urls: [source], screenPoint: point)
        let panel = FloatingPanel(keyboard: true)
        panel.hasShadow = false
        panel.title = "Convert \(source.lastPathComponent)"
        panel.contentView = NSHostingView(rootView: RingView(model: nativeRing, showSource: true))
        position(panel, size: CGSize(width: 312, height: 312), around: point)
        nativeRing.configure(source: source, tools: false, keyboard: true) { [weak self, weak panel] action in
            panel?.close(); self?.nativeRingPanel = nil
            self?.perform(action, origin: origin)
        }
        nativeRingPanel = panel
        panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func perform(_ action: RingAction, origin: ConversionOrigin) {
        guard !model.busy else { return }
        switch action {
        case .format(let format):
            var options = ConversionOptions()
            options.codec = VideoCodec(rawValue: UserDefaults.standard.string(forKey: "videoCodec") ?? "") ?? .h264
            model.convert(ConversionRequest(source: origin.urls[0], format: format, options: options), origin: origin)
        case .tool(let tool): presentTool(tool, origin: origin)
        }
    }

    private func presentTool(_ tool: FileTool, origin: ConversionOrigin) {
        toolModel?.close()
        toolPanel?.close(); toolObservation = nil
        let editor = ToolModel(tool: tool, origin: origin)
        let host = NSHostingView(rootView: ToolEditorView(model: editor))
        let panel = FloatingPanel(keyboard: true)
        panel.title = tool.title
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        position(panel, size: CGSize(width: 354, height: max(400, host.fittingSize.height)), around: origin.screenPoint)
        editor.dismiss = { [weak self, weak panel] in panel?.close(); self?.toolModel = nil; self?.toolPanel = nil; self?.toolObservation = nil }
        editor.apply = { [weak self, weak panel, weak editor] request in
            editor?.stopPreview(); panel?.close(); self?.toolPanel = nil; self?.toolModel = nil; self?.toolObservation = nil
            self?.model.convert(request, origin: origin)
        }
        toolModel = editor; toolPanel = panel
        toolObservation = editor.objectWillChange.sink { [weak self, weak panel, weak host] in
            DispatchQueue.main.async {
                guard let self, let panel, let host else { return }
                host.layoutSubtreeIfNeeded()
                self.fit(panel, to: CGSize(width: 354, height: host.fittingSize.height))
            }
        }
        panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    private func showProgress(_ job: JobModel, at point: CGPoint) {
        jobPanel?.close(); jobObservation = nil
        jobPanel = nil; jobModel = job
        let startedAt = Date()
        job.dismiss = { [weak self, weak job] in
            guard let self, self.jobModel?.id == job?.id else { return }
            self.jobPanel?.close(); self.jobObservation = nil; self.jobModel = nil; self.jobPanel = nil
        }
        jobObservation = job.objectWillChange.sink { [weak self, weak job] in
            DispatchQueue.main.async {
                guard let self, let job else { return }
                self.updateProgress(job, at: point, startedAt: startedAt)
            }
        }
        // Quick conversions should finish with just a system notification.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak job] in
            guard let self, let job else { return }
            self.updateProgress(job, at: point, startedAt: startedAt)
        }
        updateProgress(job, at: point, startedAt: startedAt)
    }

    private func updateProgress(_ job: JobModel, at point: CGPoint, startedAt: Date) {
        guard jobModel?.id == job.id else { return }
        if job.state == .complete || job.state == .cancelled { job.dismiss?(); return }
        let needsAttention = job.state == .failed || job.state == .needsSave
        guard needsAttention || Date().timeIntervalSince(startedAt) >= 0.35 else { return }
        if jobPanel == nil {
            let panel = FloatingPanel(keyboard: false)
            panel.title = "Honeycrisp conversion"
            panel.contentView = NSHostingView(rootView: JobView(model: job))
            position(panel, size: CGSize(width: 345, height: 118), around: point)
            jobPanel = panel
        }
        guard let panel = jobPanel, let host = panel.contentView else { return }
        host.layoutSubtreeIfNeeded()
        fit(panel, to: CGSize(width: 345, height: host.fittingSize.height))
        NSApp.unhideWithoutActivation()
        panel.orderFrontRegardless()
    }

    private func position(_ panel: NSPanel, size: CGSize, around point: CGPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let x = min(max(point.x - size.width / 2, bounds.minX + 12), bounds.maxX - size.width - 12)
        let y = min(max(point.y - size.height / 2, bounds.minY + 12), bounds.maxY - size.height - 12)
        panel.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: false)
    }

    private func fit(_ panel: NSPanel, to size: CGSize) {
        guard size.height.isFinite, size.height > 0 else { return }
        let bounds = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        let height = min(size.height, max(100, bounds.height - 24))
        let y = min(max(panel.frame.maxY - height, bounds.minY + 12), bounds.maxY - height - 12)
        let frame = CGRect(x: panel.frame.minX, y: y, width: size.width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func installKeyboardMonitor() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.handleKey(event) == nil
            }
            return consumed ? nil : event
        }
    }
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        if event.type == .flagsChanged {
            if nativeRing.isVisible, nativeRingPanel?.isKeyWindow == true { nativeRing.updateMode(event.modifierFlags.contains(.option)) }
            return event
        }
        if event.keyCode == 53, let editor = toolModel, toolPanel?.isKeyWindow == true { editor.close(); return nil }
        if nativeRingPanel?.isKeyWindow == true {
            switch event.keyCode {
            case 36, 76: nativeRing.activateSelection(); return nil
            case 123, 126: nativeRing.moveSelection(-1); return nil
            case 124, 125, 48: nativeRing.moveSelection(1); return nil
            case 53: nativeRing.isVisible = false; nativeRingPanel?.close(); nativeRingPanel = nil; return nil
            default: return event
            }
        }
        return event
    }

    private func buildMainMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem(); let appMenu = NSMenu()
        add(appMenu, "About Honeycrisp", #selector(about), "")
        appMenu.addItem(.separator()); add(appMenu, "Hide Honeycrisp", #selector(hideApp), "h")
        appMenu.addItem(.separator()); add(appMenu, "Quit Honeycrisp", #selector(quit), "q")
        appItem.submenu = appMenu; menu.addItem(appItem)
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: ""); let fileMenu = NSMenu(title: "File")
        add(fileMenu, "Convert a File…", #selector(addFiles), "o")
        add(fileMenu, "Save Pending Results…", #selector(savePending), "s")
        fileMenu.addItem(.separator()); add(fileMenu, "Close Window", #selector(closeWindow), "w")
        fileItem.submenu = fileMenu; menu.addItem(fileItem)
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""); let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] { editMenu.addItem(withTitle: title, action: action, keyEquivalent: key) }
        editItem.submenu = editMenu; menu.addItem(editItem)
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: ""); let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu; menu.addItem(windowItem); NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = menu
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key); item.target = self
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(addFiles): return !model.busy
        case #selector(savePending): return !model.busy && model.unsavedCount > 0
        default: return true
        }
    }

    private func rebuildStatusMenu() {
        let menu = NSMenu()
        let title = NSMenuItem(title: model.paused ? "Honeycrisp is paused" : "Hold Shift and drag a file", action: nil, keyEquivalent: "")
        title.isEnabled = false; menu.addItem(title)
        menu.addItem(.separator()); add(menu, "Convert a File…", #selector(addFiles), "")
        add(menu, model.paused ? "Resume Finder conversion" : "Pause Finder conversion", #selector(togglePause), "")
        add(menu, "Notification Settings…", #selector(notificationSettings), "")
        let codecMenu = NSMenu()
        let selectedCodec = UserDefaults.standard.string(forKey: "videoCodec") ?? "h264"
        for (title, key) in [("H.264 · Most compatible", "h264"), ("HEVC · Smaller files", "hevc")] {
            let item = NSMenuItem(title: title, action: #selector(setCodec(_:)), keyEquivalent: ""); item.target = self; item.representedObject = key; item.state = key == selectedCodec ? .on : .off; codecMenu.addItem(item)
        }
        let codec = NSMenuItem(title: "Video codec", action: nil, keyEquivalent: ""); codec.submenu = codecMenu; menu.addItem(codec)
        if model.unsavedCount > 0 {
            menu.addItem(.separator())
            add(menu, "Save \(model.unsavedCount) Pending File(s)…", #selector(savePending), "")
        }
        if !model.recent.isEmpty {
            menu.addItem(.separator())
            for record in model.recent.prefix(5) {
                let item = NSMenuItem(title: record.outputs.count == 1 ? record.outputs[0].lastPathComponent : "\(record.outputs.count) files from \(record.sourceName)", action: #selector(revealRecent(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = record.outputs; menu.addItem(item)
            }
        }
        menu.addItem(.separator()); add(menu, "About Honeycrisp", #selector(about), ""); add(menu, "Quit Honeycrisp", #selector(quit), "q")
        statusItem?.menu = menu
    }

    @objc private func addFiles() { chooseFile() }
    @objc private func savePending() { Task { await model.saveAllResults() } }
    @objc private func notificationSettings() { Task { await notifications.openSettings() } }
    @objc private func closeWindow() {
        if toolPanel?.isKeyWindow == true { toolModel?.close() }
        else if nativeRingPanel?.isKeyWindow == true { nativeRing.isVisible = false; nativeRingPanel?.close(); nativeRingPanel = nil }
        else { NSApp.keyWindow?.performClose(nil) }
    }
    @objc private func hideApp() { NSApp.hide(nil) }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func togglePause() { model.paused.toggle(); if model.paused { globalDrag.hide() }; rebuildStatusMenu() }
    @objc private func setCodec(_ sender: NSMenuItem) { UserDefaults.standard.set(sender.representedObject as? String, forKey: "videoCodec"); rebuildStatusMenu() }
    @objc private func revealRecent(_ sender: NSMenuItem) { if let urls = sender.representedObject as? [URL] { NSWorkspace.shared.activateFileViewerSelecting(urls) } }
    @objc private func about() {
        let alert = NSAlert()
        alert.messageText = "Honeycrisp"
        alert.informativeText = "A little less busywork.\n\nIn Finder: hold Shift while dragging one file, move onto a format, then release. Add Option for tools. New files are saved beside the original.\n\nYou can also choose Convert a File from the menu bar. Use arrows to choose, Return to apply, Escape to cancel, and Option for tools.\n\nAll conversions stay on your Mac. macOS 15 or later."
        alert.addButton(withTitle: "Got it"); alert.runModal()
    }

    func stop() {
        globalDrag.stop(); if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        toolModel?.close(); model.shutdown()
    }
}
