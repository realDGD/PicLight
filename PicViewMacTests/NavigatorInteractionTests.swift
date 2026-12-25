import AppKit
import XCTest
@testable import PicViewMac

@MainActor
final class NavigatorInteractionTests: XCTestCase {
    private var controller: ViewerWindowController!
    private var viewer: ViewerViewController!
    private var navigator: NavigatorView!
    private var savedHideMinimap = false

    override func setUp() async throws {
        try await super.setUp()
        TestAppKit.ensureApplication()
        savedHideMinimap = AppSettings.shared.hideMinimap
        AppSettings.shared.hideMinimap = false
        controller = ViewerWindowController()
        controller.window?.setContentSize(NSSize(width: 960, height: 720))
        TestAppKit.presentOffScreen(controller)
        viewer = controller.viewerViewController
        navigator = try XCTUnwrap(viewer.chromeViewsForTesting["minimap"] as? NavigatorView)
        viewer.session.setItems([FolderItem(url: Fixtures.url("static.png"))])
        try await waitUntil { self.navigator.hasPreviewImage }
        viewer.perform(.zoomDoubleFit)
        try await waitUntil { !self.navigator.isHidden && self.navigator.alphaValue > 0.99 }
        viewer.view.layoutSubtreeIfNeeded()
    }

    override func tearDown() async throws {
        if let controller { TestAppKit.close(controller) }
        AppSettings.shared.hideMinimap = savedHideMinimap
        navigator = nil
        viewer = nil
        controller = nil
        try await super.tearDown()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, "navigator did not reach the expected state")
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
        let image = NavigatorView.imageRect(in: navigator.bounds.insetBy(dx: 4, dy: 4),
                                            imagePixels: navigator.previewPixelSize)
        let local = CGPoint(x: image.minX + x * image.width, y: image.maxY - y * image.height)
        let window = try XCTUnwrap(controller.window)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: navigator.convert(local, to: nil),
                                               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                               clickCount: 1, pressure: 1))
    }

    func testHiddenNavigatorReappearsOnHoverAndStaysUntilPointerLeaves() async throws {
        let point = CGPoint(x: navigator.frame.midX, y: navigator.frame.midY)
        let initial = viewer.canvasViewportForTesting
        let frame = viewer.chromeSnapshot.canvasFrame
        try await waitUntil { self.navigator.isHidden }
        XCTAssertTrue(viewer.view.hitTest(point) is ImageCanvasView)
        viewer.handlePointer(atRootPoint: point)
        XCTAssertTrue(viewer.chromeSnapshot.minimap)
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(navigator.isHidden)
        XCTAssertTrue(viewer.view.hitTest(point) === navigator)
        viewer.handlePointer(atRootPoint: CGPoint(x: frame.midX, y: frame.midY))
        try await waitUntil { self.navigator.isHidden }
        let corner = CGPoint(x: frame.maxX - 1, y: frame.minY + 1)
        viewer.handlePointer(atRootPoint: corner)
        XCTAssertTrue(viewer.chromeSnapshot.minimap)
        XCTAssertEqual(viewer.chromeSnapshot.canvasFrame, frame)
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter, initial.normalizedCenter)
        XCTAssertEqual(viewer.canvasViewportForTesting.zoomScale, initial.zoomScale)
    }

    func testPanningShowsNavigatorAgainWithoutAnotherZoom() async throws {
        try await waitUntil { self.navigator.isHidden }
        let canvas = viewer.canvasViewForTesting
        canvas.wheelMode = .pan
        let zoom = canvas.viewport.zoomScale
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                          wheel1: 12, wheel2: 0, wheel3: 0))
        canvas.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(navigator.isHidden)
        XCTAssertEqual(canvas.viewport.zoomScale, zoom)
    }

    func testPressOutsideOutlineThenDragInOneGesture() throws {
        viewer.canvasViewForTesting.zoomBy(factor: 2)
        let start = try mouse(.leftMouseDown, x: 0.25, y: 0.28)
        let point = viewer.view.convert(start.locationInWindow, from: nil)
        XCTAssertTrue(viewer.view.hitTest(point) === navigator, "the preview must route clicks to the navigator")
        let window = try XCTUnwrap(controller.window)
        window.sendEvent(start)
        XCTAssertTrue(navigator.isDraggingViewport)
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter.x, 0.25, accuracy: 0.01)
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter.y, 0.28, accuracy: 0.01)
        window.sendEvent(try mouse(.leftMouseDragged, x: 0.60, y: 0.57))
        let center = viewer.canvasViewportForTesting.normalizedCenter
        XCTAssertEqual(center.x, 0.60, accuracy: 0.01)
        XCTAssertEqual(center.y, 0.57, accuracy: 0.01)
        window.sendEvent(try mouse(.leftMouseUp, x: 0.60, y: 0.57))
        navigator.mouseDragged(with: try mouse(.leftMouseDragged, x: 0.30, y: 0.30))
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter, center)
    }

    func testPressNearImageEdgeMovesOutlineOnFirstSmallDrag() throws {
        let window = try XCTUnwrap(controller.window)
        window.sendEvent(try mouse(.leftMouseDown, x: 0.03, y: 0.04))
        XCTAssertEqual(navigator.visibleNormalizedRect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(navigator.visibleNormalizedRect.minY, 0, accuracy: 0.001)
        window.sendEvent(try mouse(.leftMouseDragged, x: 0.06, y: 0.08))
        XCTAssertEqual(navigator.visibleNormalizedRect.minX, 0.03, accuracy: 0.005)
        XCTAssertEqual(navigator.visibleNormalizedRect.minY, 0.04, accuracy: 0.005)
        window.sendEvent(try mouse(.leftMouseUp, x: 0.06, y: 0.08))
    }

    func testPressInsideOutlinePreservesGrabPointDuringSlowDrag() async throws {
        let initial = viewer.canvasViewportForTesting.normalizedCenter
        let window = try XCTUnwrap(controller.window)
        window.sendEvent(try mouse(.leftMouseDown, x: 0.42, y: 0.45))
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter, initial)
        window.sendEvent(try mouse(.leftMouseDragged, x: 0.52, y: 0.53))
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter.x, initial.x + 0.10, accuracy: 0.01)
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedCenter.y, initial.y + 0.08, accuracy: 0.01)
        viewer.handlePointer(atRootPoint: .zero)
        window.sendEvent(try mouse(.leftMouseDragged, x: -1, y: -1))
        XCTAssertEqual(navigator.visibleNormalizedRect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(navigator.visibleNormalizedRect.minY, 0, accuracy: 0.001)
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(navigator.isHidden)
        window.sendEvent(try mouse(.leftMouseUp, x: -1, y: -1))
        XCTAssertFalse(navigator.isDraggingViewport)
        try await waitUntil { self.navigator.isHidden }
    }

    func testHoverRespectsHiddenSettingImmersiveAndFit() async throws {
        let point = CGPoint(x: navigator.frame.midX, y: navigator.frame.midY)
        AppSettings.shared.hideMinimap = true
        viewer.handlePointer(atRootPoint: point)
        XCTAssertFalse(viewer.chromeSnapshot.minimap)
        AppSettings.shared.hideMinimap = false
        viewer.perform(.toggleImmersive)
        viewer.handlePointer(atRootPoint: point)
        XCTAssertFalse(viewer.chromeSnapshot.minimap)
        viewer.perform(.toggleImmersive)
        viewer.perform(.zoomToFit)
        viewer.handlePointer(atRootPoint: point)
        XCTAssertFalse(viewer.chromeSnapshot.minimap)
        try await waitUntil { self.navigator.isHidden }
        XCTAssertTrue(viewer.view.hitTest(point) is ImageCanvasView)
    }
}
