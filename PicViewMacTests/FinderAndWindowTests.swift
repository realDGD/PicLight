import AppKit
import XCTest
@testable import PicViewMac

@MainActor
final class FinderAndWindowTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        TestAppKit.ensureApplication()
    }

    private let header = Data([0, 0, 0, 1]) + Data("Bud1".utf8)

    private func record(_ name: String, _ tag: String, _ options: [String: Any]) throws -> Data {
        func integer(_ n: Int) -> Data {
            withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }
        }
        let payload = try PropertyListSerialization.data(fromPropertyList: options, format: .binary, options: 0)
        var result = integer(name.utf16.count)
        result.append(try XCTUnwrap(name.data(using: .utf16BigEndian)))
        result.append(Data((tag + "blob").utf8))
        result.append(integer(payload.count))
        result.append(payload)
        return result
    }

    func testFinderRecordsAreFolderSpecificAndPreferModernColumns() throws {
        var data = header
        data += try record("图", "lsvp", ["sortColumn": "name", "columns": ["name": ["ascending": false]]])
        data += try record("图片", "lsvp", ["sortColumn": "name"])
        data += try record("图片", "lsvC", ["sortColumn": "dateAdded",
                                        "columns": [["identifier": "dateAdded", "ascending": true]]])
        data += try record("相册", "icvp", ["arrangeBy": "dateModified"])
        XCTAssertEqual(FinderOrder.parse(data, folder: "图"), FinderOrder(key: .filename, direction: .descending))
        XCTAssertEqual(FinderOrder.parse(data, folder: "图片"), FinderOrder(key: .dateAdded, direction: .ascending))
        XCTAssertEqual(FinderOrder.parse(data, folder: "相册"), FinderOrder(key: .modificationDate, direction: .descending))
        XCTAssertNil(FinderOrder.parse(data, folder: "片"))
        XCTAssertNil(FinderOrder.parse(data.dropLast(), folder: "相册"))
    }

    func testMissingFolderRecordUsesFinderDefaultsBeforeAppOrder() throws {
        let finder: [String: Any] = [
            "FXPreferredViewStyle": "clmv",
            "StandardViewOptions": ["ColumnViewOptions": ["ArrangeBy": "dnam"]]
        ]
        let store = header + (try record("Other", "lsvC", ["sortColumn": "size"]))
        let byName = FinderOrder(key: .filename, direction: .ascending)
        XCTAssertEqual(FinderOrder.resolve(store, folder: "Photos", finder: finder), byName)
        XCTAssertEqual(FinderOrder.resolve(nil, folder: "Photos", finder: finder), byName)
        XCTAssertNil(FinderOrder.resolve(nil, folder: "Photos", finder: [:]))
        let local = store + (try record("Photos", "lsvC", ["sortColumn": "dateModified"]))
        XCTAssertEqual(FinderOrder.resolve(local, folder: "Photos", finder: finder),
                       FinderOrder(key: .modificationDate, direction: .descending))
        let list: [String: Any] = [
            "FXPreferredViewStyle": "Nlsv",
            "StandardViewSettings": ["ExtendedListViewSettingsV2": [
                "sortColumn": "name", "columns": [["identifier": "name", "ascending": false]]
            ]]
        ]
        XCTAssertEqual(FinderOrder.resolve(nil, folder: "Photos", finder: list),
                       FinderOrder(key: .filename, direction: .descending))
    }

    func testFinderNavigationAndLocalSortDoNotAlterOtherWindows() async throws {
        let root = try Fixtures.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let options = try record("Photos", "lsvC", ["sortColumn": "dateModified",
            "columns": [["identifier": "dateModified", "ascending": false]]])
        try (header + options).write(to: root.appendingPathComponent(".DS_Store"))
        for (i, name) in ["b.png", "a.png", "c.png"].enumerated() {
            let url = directory.appendingPathComponent(name)
            try FileManager.default.copyItem(at: Fixtures.url("static.png"), to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(i * 60))],
                                                  ofItemAtPath: url.path)
        }
        let viewer = ViewerViewController()
        viewer.loadViewIfNeeded()
        defer { viewer.cancelFolderRequest() }
        let other = FolderSession()
        let original = other.sortDirection
        let file = directory.appendingPathComponent("a.png")
        viewer.open(url: file, inheritFinderOrder: true)
        for _ in 0..<200 where viewer.session.items.count < 3 { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertEqual(viewer.session.items.map(\.displayName), ["c.png", "a.png", "b.png"])
        XCTAssertEqual(viewer.session.currentIndex, 1)
        viewer.perform(.nextImage)
        XCTAssertEqual(viewer.session.currentItem?.displayName, "b.png")
        viewer.perform(.previousImage)
        viewer.perform(.toggleSortDirection)
        for _ in 0..<200 where viewer.session.items.first?.displayName != "b.png" {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(viewer.session.items.map(\.displayName), ["b.png", "a.png", "c.png"])
        XCTAssertEqual(viewer.session.currentItem?.displayName, "a.png")
        XCTAssertEqual(other.sortDirection, original)
        viewer.open(url: file)
        XCTAssertNil(viewer.session.finderOrder)
    }

    func testAddedDateAndKindAreLoadedOnlyWhenSortingByThem() async throws {
        let items = ["static.png", "static.jpg"].map { FolderItem(url: Fixtures.url($0)) }
        let kinds = await ImageSort.sortedInBackground(items, by: .kind, direction: .ascending)
        XCTAssertTrue(kinds.allSatisfy { $0.kind != nil && $0.dateAdded == nil })
        let dates = await ImageSort.sortedInBackground(items, by: .dateAdded, direction: .descending)
        for item in dates {
            let values = try item.url.resourceValues(forKeys: [.addedToDirectoryDateKey])
            XCTAssertEqual(item.dateAdded, values.addedToDirectoryDate)
            XCTAssertNil(item.kind)
        }
    }

    func testInactiveHoverAndFirstClick() throws {
        let controller = ViewerWindowController()
        TestAppKit.presentOffScreen(controller)
        defer { TestAppKit.close(controller) }
        let viewer = controller.viewerViewController
        let window = try XCTUnwrap(controller.window as? ViewerWindow)
        window.resignKey()
        XCTAssertFalse(window.isKeyWindow)
        let root = viewer.view
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(root.trackingAreas.contains { $0.options.contains([.activeAlways, .mouseMoved]) })
        func hover(_ rect: NSRect) throws {
            let location = root.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            root.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: location,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0)))
        }
        try hover(viewer.titlebarRevealZones.a)
        XCTAssertFalse(try XCTUnwrap(window.standardWindowButton(.closeButton)).isHidden)
        try hover(viewer.titlebarRevealZones.b)
        XCTAssertEqual(window.titlebarState, .full)
        try hover(viewer.toolDockRevealZone)
        XCTAssertTrue(viewer.toolDockVisibilityForTesting.pointerInZone)
        XCTAssertFalse(window.isKeyWindow)
        let dock = try XCTUnwrap(viewer.chromeViewsForTesting["toolDock"] as? ViewerToolDockView)
        XCTAssertTrue(dock.commandButtons.allSatisfy { $0.acceptsFirstMouse(for: nil) })
        XCTAssertTrue(try XCTUnwrap(controller.drawerTitlebarButton).acceptsFirstMouse(for: nil))
        XCTAssertTrue(viewer.canvasViewForTesting.acceptsFirstMouse(for: nil))
    }

    func testPlacementRevealsOnFrameChangeOrTimeout() async throws {
        let controller = ViewerWindowController()
        let window = try XCTUnwrap(controller.window as? ViewerWindow)
        defer { controller.close() }
        window.applyTitlebarMode(.autoHide)
        window.applyTitlebarState(.hidden)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        XCTAssertTrue(close.isHidden)
        controller.waitForInitialPlacement()
        XCTAssertEqual(window.alphaValue, 0)
        window.refreshTrafficLights()
        XCTAssertFalse(close.isHidden)
        XCTAssertEqual(close.alphaValue, 1)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: window))
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertTrue(close.isHidden)
        let second = ViewerWindowController()
        defer { second.close() }
        second.waitForInitialPlacement()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(second.window?.alphaValue, 1)
        XCTAssertEqual((second.window as? ViewerWindow)?.awaitingInitialPlacement, false)
    }
}
