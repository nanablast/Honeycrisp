import AppKit
import SwiftUI
import Combine
import ServiceManagement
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
    private var launchAtLoginEnabled = false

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
        statusItem?.button?.image = HoneycrispStatusBarIcon.makeImage()
        statusItem?.button?.toolTip = "Honeycrisp — hold Shift and drag a file"
        rebuildStatusMenu()
        refreshLaunchAtLoginStatusAsync()
        installKeyboardMonitor()
    }

    func chooseFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose files to convert"; panel.prompt = "Choose"
        panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { openFiles(panel.urls) }
    }

    func openFiles(_ urls: [URL]) {
        if !started { start() }
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else {
            let alert = NSAlert(); alert.messageText = "Choose an existing file or folder."
            alert.informativeText = "The selected item could not be found."
            alert.runModal(); return
        }
        guard !model.busy else { return }
        nativeRingPanel?.close()
        let point = NSEvent.mouseLocation
        let origin = ConversionOrigin(urls: existing, screenPoint: point)
        let panel = FloatingPanel(keyboard: true)
        panel.hasShadow = false
        panel.title = existing.count == 1 ? "Convert \(existing[0].lastPathComponent)" : "Convert \(existing.count) items"
        panel.contentView = NSHostingView(rootView: RingView(model: nativeRing, showSource: true))
        position(panel, size: CGSize(width: 312, height: 312), around: point)
        nativeRing.configure(sources: existing, tools: false, keyboard: true) { [weak self, weak panel] action in
            panel?.close(); self?.nativeRingPanel = nil
            self?.perform(action, origin: origin)
        }
        nativeRingPanel = panel
        panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func perform(_ action: RingAction, origin: ConversionOrigin) {
        guard !model.busy, !origin.urls.isEmpty else { return }
        switch action {
        case .format(let format):
            var options = ConversionOptions()
            options.codec = VideoCodec(rawValue: UserDefaults.standard.string(forKey: "videoCodec") ?? "") ?? .h264
            model.convert(ConversionRequest(sources: origin.urls, format: format, options: options), origin: origin)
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
        case #selector(addFiles), #selector(convertClipboard): return !model.busy
        case #selector(savePending): return !model.busy && model.unsavedCount > 0
        default: return true
        }
    }

    private func rebuildStatusMenu() {
        let menu = NSMenu()
        let title = NSMenuItem(title: model.paused ? "Honeycrisp is paused" : "Hold Shift and drag files", action: nil, keyEquivalent: "")
        title.isEnabled = false; menu.addItem(title)
        menu.addItem(.separator())
        add(menu, "Convert Files…", #selector(addFiles), "")
        add(menu, "Convert Clipboard…", #selector(convertClipboard), "")
        add(menu, model.paused ? "Resume Finder conversion" : "Pause Finder conversion", #selector(togglePause), "")
        add(menu, "Notification Settings…", #selector(notificationSettings), "")
        let launchItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = launchAtLoginEnabled ? .on : .off
        menu.addItem(launchItem)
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
                let title = record.outputs.count == 1 ? record.outputs[0].lastPathComponent : "\(record.outputs.count) files from \(record.sourceName)"
                let item = NSMenuItem(title: title, action: #selector(revealRecent(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = record.outputs
                let sub = NSMenu()
                let showItem = NSMenuItem(title: "Show in Finder", action: #selector(revealRecent(_:)), keyEquivalent: "")
                showItem.target = self; showItem.representedObject = record.outputs
                let copyItem = NSMenuItem(title: "Copy Result to Clipboard", action: #selector(copyRecent(_:)), keyEquivalent: "")
                copyItem.target = self; copyItem.representedObject = record.outputs
                sub.addItem(showItem); sub.addItem(copyItem)
                item.submenu = sub
                menu.addItem(item)
            }
        }
        menu.addItem(.separator()); add(menu, "About Honeycrisp", #selector(about), ""); add(menu, "Quit Honeycrisp", #selector(quit), "q")
        statusItem?.menu = menu
    }

    @objc private func addFiles() { chooseFile() }
    @objc private func convertClipboard() {
        guard !model.busy else { return }
        let pasteboard = NSPasteboard.general
        let fileURLs = FilePasteboard.urls(from: pasteboard).filter { FileManager.default.fileExists(atPath: $0.path) }
        if !fileURLs.isEmpty {
            openFiles(fileURLs)
            return
        }

        let stagingDir = model.sessionDirectory.appendingPathComponent("clipboard-staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let imageCandidates: [(NSPasteboard.PasteboardType, String)] = [
            (NSPasteboard.PasteboardType("com.compuserve.gif"), "gif"),
            (.png, "png"),
            (.tiff, "tiff")
        ]
        for (type, ext) in imageCandidates {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                let staged = stagingDir.appendingPathComponent("Clipboard-\(UUID().uuidString.prefix(6)).\(ext)")
                if (try? data.write(to: staged)) != nil {
                    openFiles([staged])
                    return
                }
            }
        }

        if let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let looksMarkdown = text.contains("# ") || text.contains("```") || text.contains("\n- ") || text.contains("\n| ")
            let ext = looksMarkdown ? "md" : "txt"
            let staged = stagingDir.appendingPathComponent("Clipboard-\(UUID().uuidString.prefix(6)).\(ext)")
            if (try? text.write(to: staged, atomically: true, encoding: .utf8)) != nil {
                openFiles([staged])
                return
            }
        }

        NSSound.beep()
        let alert = NSAlert()
        alert.messageText = "Nothing to convert on Clipboard"
        alert.informativeText = "Copy files, an image, Markdown, or plain text first."
        alert.runModal()
    }
    private func refreshLaunchAtLoginStatusAsync() {
        Task.detached(priority: .utility) { [weak self] in
            let enabled = SMAppService.mainApp.status == .enabled
            await MainActor.run { [weak self] in
                guard let self, self.launchAtLoginEnabled != enabled else { return }
                self.launchAtLoginEnabled = enabled
                self.rebuildStatusMenu()
            }
        }
    }
    @objc private func toggleLaunchAtLogin() {
        Task.detached(priority: .userInitiated) { [weak self] in
            let service = SMAppService.mainApp
            var didError = false
            do {
                if service.status == .enabled {
                    try await service.unregister()
                } else {
                    try service.register()
                }
            } catch {
                didError = true
            }
            let enabled = service.status == .enabled
            await MainActor.run { [weak self] in
                if didError {
                    NSSound.beep()
                }
                guard let self else { return }
                self.launchAtLoginEnabled = enabled
                self.rebuildStatusMenu()
            }
        }
    }
    @objc private func copyRecent(_ sender: NSMenuItem) {
        guard let urls = sender.representedObject as? [URL] else { return }
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(existing as [NSURL])
    }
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

private enum HoneycrispStatusBarIcon {
    static func makeImage() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setShouldAntialias(true)
            ctx.setAllowsAntialiasing(true)

            let strokeWidth: CGFloat = 1.20
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            // Top-left source document (outlined)
            ctx.addPath(documentPath(x: 2.3, y: 9.4, width: 5.0, height: 6.0, fold: 1.75, radius: 1.05))
            ctx.strokePath()

            // Bottom-right converted document (filled)
            ctx.addPath(documentPath(x: 10.35, y: 2.0, width: 5.85, height: 6.8, fold: 2.0, radius: 1.3))
            ctx.fillPath()

            // Top-right curved conversion arrow (left -> right-down)
            let topArc = CGMutablePath()
            topArc.move(to: CGPoint(x: 9.4, y: 14.1))
            topArc.addQuadCurve(to: CGPoint(x: 13.5, y: 10.65), control: CGPoint(x: 13.5, y: 14.1))
            ctx.addPath(topArc)
            ctx.strokePath()

            let topChevron = CGMutablePath()
            topChevron.move(to: CGPoint(x: 12.15, y: 11.95))
            topChevron.addLine(to: CGPoint(x: 13.5, y: 10.5))
            topChevron.addLine(to: CGPoint(x: 14.85, y: 11.95))
            ctx.addPath(topChevron)
            ctx.strokePath()

            // Bottom-left curved conversion arrow (right -> left-up)
            let bottomArc = CGMutablePath()
            bottomArc.move(to: CGPoint(x: 8.6, y: 3.9))
            bottomArc.addQuadCurve(to: CGPoint(x: 4.5, y: 7.35), control: CGPoint(x: 4.5, y: 3.9))
            ctx.addPath(bottomArc)
            ctx.strokePath()

            let bottomChevron = CGMutablePath()
            bottomChevron.move(to: CGPoint(x: 3.15, y: 6.05))
            bottomChevron.addLine(to: CGPoint(x: 4.5, y: 7.5))
            bottomChevron.addLine(to: CGPoint(x: 5.85, y: 6.05))
            ctx.addPath(bottomChevron)
            ctx.strokePath()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Honeycrisp"
        return image
    }

    private static func documentPath(
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat,
        fold: CGFloat,
        radius: CGFloat
    ) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x + radius, y: y))
        path.addLine(to: CGPoint(x: x + width - radius, y: y))
        path.addQuadCurve(to: CGPoint(x: x + width, y: y + radius), control: CGPoint(x: x + width, y: y))
        path.addLine(to: CGPoint(x: x + width, y: y + height - fold))
        path.addLine(to: CGPoint(x: x + width - fold, y: y + height))
        path.addLine(to: CGPoint(x: x + radius, y: y + height))
        path.addQuadCurve(to: CGPoint(x: x, y: y + height - radius), control: CGPoint(x: x, y: y + height))
        path.addLine(to: CGPoint(x: x, y: y + radius))
        path.addQuadCurve(to: CGPoint(x: x + radius, y: y), control: CGPoint(x: x, y: y))
        path.closeSubpath()
        return path
    }
}
