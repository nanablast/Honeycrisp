import Testing
import AppKit
@testable import Honeycrisp

@Suite(.serialized)
@MainActor struct GlobalDragControllerTests {
    @Test func pollingRunsOnlyWhileLeftMouseButtonIsHeld() {
        _ = NSApplication.shared
        let model = AppModel()
        defer { model.shutdown() }
        let controller = GlobalDragController(model: model)
        defer { controller.stop() }

        controller.start()
        #expect(!controller.isPolling)

        controller.handleGlobalMouseEvent(type: .leftMouseDown, leftMouseDown: true)
        #expect(controller.isPolling)

        controller.handleGlobalMouseEvent(type: .leftMouseUp, leftMouseDown: false)
        #expect(!controller.isPolling)

        controller.handleGlobalMouseEvent(type: .leftMouseDragged, leftMouseDown: true)
        #expect(controller.isPolling)

        controller.stop()
        #expect(!controller.isPolling)
    }
}
