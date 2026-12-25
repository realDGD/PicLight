import AppKit
import XCTest
@testable import PicViewMac

@MainActor
final class ViewerReliabilityTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        TestAppKit.ensureApplication()
    }

    private func makeViewer(_ names: [String] = [], decoder: any ImageDecoding = ImageIODecoder()) -> ViewerViewController {
        let viewer = ViewerViewController(decoder: decoder, thumbnails: ThumbnailPipeline())
        viewer.loadViewIfNeeded()
        viewer.session.setItems(names.map { FolderItem(url: Fixtures.url($0)) })
        return viewer
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        _ = try XCTUnwrap(condition() ? true : nil, "viewer did not reach expected state")
    }

    func testReturningBeforeTheNextDecodeRestoresTitleAndBitmap() async throws {
        let viewer = makeViewer(["static.png", "static.jpg"])
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.currentImage != nil }
        var title: String?
        viewer.onTitleChanged = { title = $0 }
        viewer.perform(.nextImage)
        viewer.perform(.previousImage)
        try await waitUntil { viewer.viewerState.currentImage != nil }
        XCTAssertEqual(title, "static.png")
        XCTAssertEqual(viewer.viewerState.descriptor?.sourceURL, Fixtures.url("static.png"))
        XCTAssertTrue(viewer.isCommandAvailable(.copyImage))
    }

    func testBadFileDoesNotPreventReturningToPreviousPicture() async throws {
        let viewer = makeViewer(["static.png", "corrupt.png"])
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.currentImage != nil }
        viewer.perform(.nextImage)
        try await waitUntil { viewer.viewerState.errorMessage != nil }
        XCTAssertTrue(viewer.isCommandAvailable(.moveToTrash))
        viewer.perform(.previousImage)
        try await waitUntil { viewer.viewerState.currentImage != nil }
        XCTAssertNil(viewer.viewerState.errorMessage)
        XCTAssertEqual(viewer.viewerState.currentImage?.width, 64)
    }

    func testNoTrashUntilSelectedPictureMatchesCanvasAndEmptyStopsLoading() async throws {
        let viewer = makeViewer(["static.png", "oversized-detail.png"])
        defer { viewer.cancelFolderRequest() }
        viewer.session.setDirectory(Fixtures.directory)
        try await waitUntil { viewer.viewerState.currentImage != nil }
        XCTAssertTrue(viewer.isCommandAvailable(.moveToTrash))
        var trashed = [URL]()
        viewer.trashFile = { trashed.append($0) }
        viewer.perform(.nextImage)
        viewer.perform(.moveToTrash)
        viewer.perform(.moveToTrashWithoutConfirmation)
        XCTAssertTrue(trashed.isEmpty)
        XCTAssertFalse(viewer.isCommandAvailable(.moveToTrash))
        XCTAssertFalse(viewer.isCommandAvailable(.moveToTrashWithoutConfirmation))
        viewer.session.setItems([])
        XCTAssertFalse(viewer.isShowingPicture)
        XCTAssertEqual(viewer.emptyStateReasonForTesting, .folderHasNoImages)
    }

    func testExplicitHiddenOrMissingFileCannotOpenNeighbor() async throws {
        let directory = try Fixtures.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hidden = directory.appendingPathComponent(".hidden.png")
        try FileManager.default.copyItem(at: Fixtures.url("static.png"), to: hidden)
        try FileManager.default.copyItem(at: Fixtures.url("static.jpg"), to: directory.appendingPathComponent("neighbor.jpg"))
        let viewer = makeViewer()
        defer { viewer.cancelFolderRequest() }
        viewer.open(url: hidden)
        try await waitUntil { viewer.session.items.count == 2 && viewer.viewerState.currentImage != nil }
        XCTAssertEqual(viewer.viewerState.descriptor?.sourceURL.lastPathComponent, ".hidden.png")
        viewer.open(url: directory.appendingPathComponent("missing.png"))
        try await waitUntil { viewer.viewerState.errorMessage != nil }
        XCTAssertNil(viewer.viewerState.currentImage)
        XCTAssertNotEqual(viewer.session.currentItem?.displayName, "neighbor.jpg")
        XCTAssertFalse(viewer.isCommandAvailable(.moveToTrash))
    }

    func testPageHasOwnGeometryAndCannotOverwriteNewFile() async throws {
        let viewer = makeViewer(["multipage.tiff", "static.png"])
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.isMultiPage }
        viewer.perform(.nextPage)
        try await waitUntil { viewer.viewerState.currentImage?.width == 30 }
        XCTAssertEqual(viewer.viewerState.pageIndex, 1)
        XCTAssertEqual(viewer.canvasViewForTesting.imagePixelSize, CGSize(width: 30, height: 40))
        XCTAssertEqual(viewer.viewerState.metadata?.fields["像素尺寸"], "30 × 40")
        viewer.perform(.nextPage)
        viewer.perform(.nextImage)
        try await waitUntil { viewer.viewerState.descriptor?.sourceURL.lastPathComponent == "static.png" }
        XCTAssertEqual(viewer.viewerState.pageIndex, 0)
        XCTAssertEqual(viewer.viewerState.currentImage?.width, 64)
    }

    func testLateTIFFPageCannotReplaceNextImageOrRepopulateClosedViewer() async throws {
        for close in [false, true] {
            let decoder = ControlledPageDecoder()
            let viewer = makeViewer(["multipage.tiff", "static.png"], decoder: decoder)
            defer {
                decoder.releasePage()
                viewer.cancelFolderRequest()
            }
            try await waitUntil { viewer.viewerState.isMultiPage }
            viewer.perform(.nextPage)
            try await waitUntil { decoder.hasPendingPage }
            if close {
                viewer.cancelFolderRequest()
            } else {
                viewer.perform(.nextImage)
                try await waitUntil { viewer.viewerState.currentImage?.width == 64 }
            }
            decoder.releasePage()
            try await waitUntil { decoder.didReturnPage }
            await Task.yield()
            XCTAssertEqual(viewer.viewerState.currentImage?.width, close ? nil : 64)
            XCTAssertEqual(viewer.viewerState.pageIndex, 0)
        }
    }

    func testSuccessivePageCommandsUseThePendingPage() async throws {
        let viewer = makeViewer(["multipage.tiff"])
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.isMultiPage }
        viewer.perform(.nextPage)
        viewer.perform(.nextPage)
        try await waitUntil { viewer.viewerState.currentImage?.width == 50 }
        XCTAssertEqual(viewer.viewerState.pageDescription, "3 / 3")
        XCTAssertEqual(viewer.canvasViewForTesting.imagePixelSize, CGSize(width: 50, height: 20))
    }

    func testFirstPictureArrivesWhileFolderScanIsStillPending() async throws {
        let directory = try Fixtures.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["a.png", "z.png"] {
            try FileManager.default.copyItem(at: Fixtures.url("static.png"), to: directory.appendingPathComponent(name))
        }
        let decoder = CountingDecoder(document: .still)
        let viewer = makeViewer(decoder: decoder)
        let scanner = HeldScanner()
        viewer.folderScanner = scanner
        defer { viewer.cancelFolderRequest() }
        viewer.open(url: directory.appendingPathComponent("z.png"))
        try await waitUntil { viewer.viewerState.currentImage != nil }
        XCTAssertEqual(viewer.session.items.count, 1)
        XCTAssertEqual(viewer.session.currentItem?.displayName, "z.png")
        XCTAssertFalse(viewer.isCommandAvailable(.moveToTrash))
        await scanner.resume()
        try await waitUntil { viewer.session.items.count == 2 }
        XCTAssertTrue(viewer.isCommandAvailable(.moveToTrash))
        XCTAssertEqual(viewer.session.currentItem?.displayName, "z.png")
        XCTAssertEqual(decoder.requestedNames.filter { $0 == "z.png" }.count, 1)
    }

    func testFailedPageKeepsTheLastReadableBitmapAndPageNumber() async throws {
        let viewer = makeViewer(["multipage.tiff"], decoder: ControlledPageDecoder(failPage: true))
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.isMultiPage }
        let first = try XCTUnwrap(viewer.viewerState.currentImage)
        viewer.perform(.nextPage)
        try await waitUntil { viewer.viewerState.errorMessage != nil }
        XCTAssertTrue(viewer.viewerState.currentImage === first)
        XCTAssertEqual(viewer.viewerState.pageDescription, "1 / 3")
        XCTAssertTrue(viewer.isCommandAvailable(.copyImage))
    }

    func testReplacementBlocksTrashAndInPlaceSaveRefreshes() async throws {
        let directory = try Fixtures.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("picture.png")
        try FileManager.default.copyItem(at: Fixtures.url("static.png"), to: url)
        let viewer = makeViewer()
        defer { viewer.cancelFolderRequest() }
        viewer.open(url: url)
        try await waitUntil { viewer.viewerState.currentImage?.width == 64 }
        let before = SourceFileIdentity.read(at: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(contentsOf: Fixtures.url("wide-gradient.png")))
        try handle.close()
        XCTAssertEqual(before.inode, SourceFileIdentity.read(at: url).inode)
        XCTAssertFalse(viewer.isCommandAvailable(.copyImage))
        XCTAssertFalse(viewer.isCommandAvailable(.moveToTrashWithoutConfirmation))
        try await waitUntil { viewer.viewerState.currentImage?.width == 8192 }
        XCTAssertTrue(viewer.isCommandAvailable(.moveToTrash))
    }

    func testClosedWindowsLeaveTheApplicationAndReleaseImages() async throws {
        let app = AppEnvironment()
        weak var last: ViewerWindowController?
        for _ in 0..<3 {
            let controller = app.newViewerWindow(show: false)
            TestAppKit.presentOffScreen(controller)
            last = controller
            let viewer = controller.viewerViewController
            viewer.session.setItems([FolderItem(url: Fixtures.url("static.png"))])
            try await waitUntil { viewer.viewerState.currentImage != nil }
            controller.close()
            XCTAssertNil(viewer.viewerState.currentImage)
            XCTAssertEqual(app.viewerCount, 0)
        }
        try await waitUntil { last == nil }
    }

    func testGallerySelectionDefersMainDecodeUntilReturn() async throws {
        let decoder = CountingDecoder(document: .still)
        let viewer = makeViewer(["static.png", "oversized-detail.png"], decoder: decoder)
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.currentImage != nil }
        viewer.enterFolderBrowser()
        let browser = try XCTUnwrap(viewer.folderBrowserForTesting)
        browser.select(1)
        XCTAssertFalse(viewer.isShowingPicture)
        XCTAssertTrue(viewer.isCommandAvailable(.moveToTrash))
        XCTAssertFalse(decoder.requestedNames.contains("oversized-detail.png"))
        viewer.leaveFolderBrowser()
        try await waitUntil { viewer.viewerState.descriptor?.sourceURL.lastPathComponent == "oversized-detail.png" }
        XCTAssertEqual(decoder.requestedNames.filter { $0 == "oversized-detail.png" }.count, 1)
    }

    func testGalleryTrashUsesOnlyTheHighlightAndRechecksItsVersion() async throws {
        let directory = try Fixtures.makeScratchDirectory("gallery-trash")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("a.png")
        let second = directory.appendingPathComponent("b.png")
        for url in [first, second] { try FileManager.default.copyItem(at: Fixtures.url("static.png"), to: url) }
        let viewer = makeViewer()
        defer { viewer.cancelFolderRequest() }
        var targets = [URL]()
        viewer.trashFile = { targets.append($0) }
        viewer.session.setItems([FolderItem(url: first), FolderItem(url: second)])
        try await waitUntil { viewer.viewerState.currentImage != nil }
        viewer.enterFolderBrowser()
        let browser = try XCTUnwrap(viewer.folderBrowserForTesting)
        browser.select(1)
        try Data(contentsOf: Fixtures.url("wide-gradient.png")).write(to: second, options: .atomic)
        viewer.perform(.moveToTrashWithoutConfirmation)
        XCTAssertTrue(targets.isEmpty)
        browser.select(0)
        browser.select(1)
        viewer.perform(.moveToTrashWithoutConfirmation)
        XCTAssertEqual(targets, [second])
        XCTAssertEqual(viewer.session.currentItem?.url, first)
    }

    func testImageTransformDoesNotFollowSelection() async throws {
        let viewer = makeViewer(["static.png", "static.jpg"])
        defer { viewer.cancelFolderRequest() }
        try await waitUntil { viewer.viewerState.currentImage != nil }
        viewer.perform(.rotateClockwise)
        viewer.perform(.toggleMirror)
        viewer.perform(.nextImage)
        try await waitUntil { viewer.viewerState.descriptor?.sourceURL.lastPathComponent == "static.jpg" }
        XCTAssertEqual(viewer.canvasViewportForTesting.normalizedQuarterTurns, 0)
        XCTAssertFalse(viewer.canvasViewportForTesting.mirroredHorizontally)
    }

    func testSharedSortKeepsLatestSelectionPageAndZoomAcrossViewers() async throws {
        try await SharedSettingsScope.preservingSort(key: .filename, direction: .ascending) {
            let names = ["multipage.tiff", "static.jpg", "static.png"]
            let first = makeViewer(names), second = makeViewer(names)
            defer { first.cancelFolderRequest(); second.cancelFolderRequest() }
            try await waitUntil { first.viewerState.isMultiPage && second.viewerState.isMultiPage }
            first.perform(.nextPage)
            try await waitUntil { first.viewerState.pageIndex == 1 }
            first.perform(.zoomActualPixels)
            let zoom = first.canvasViewportForTesting.zoomScale
            AppSettings.shared.sortDirection = .descending
            second.perform(.nextImage)
            try await waitUntil {
                first.session.items.first?.displayName == "static.png"
                    && second.session.items.first?.displayName == "static.png"
            }
            XCTAssertEqual(first.session.currentItem?.displayName, "multipage.tiff")
            XCTAssertEqual(first.viewerState.pageIndex, 1)
            XCTAssertEqual(first.canvasViewportForTesting.zoomScale, zoom)
            XCTAssertEqual(second.session.currentItem?.displayName, "static.jpg")
        }
    }

    func testSortAndTitleSettingsApplyToExistingWindow() async throws {
        let settings = AppSettings.shared
        let bar = settings.titlebar, filename = settings.showTopFilename
        defer { settings.titlebar = bar; settings.showTopFilename = filename }
        settings.titlebar = .alwaysVisible
        settings.showTopFilename = true
        try await SharedSettingsScope.preservingSort(key: .filename, direction: .ascending) {
            let viewer = makeViewer()
            let controller = ViewerWindowController(viewer: viewer)
            TestAppKit.presentOffScreen(controller)
            defer { controller.close() }
            viewer.session.setDirectory(Fixtures.directory)
            viewer.session.setItems(["static.jpg", "static.png"].map { FolderItem(url: Fixtures.url($0)) })
            try await waitUntil { viewer.viewerState.currentImage != nil }
            let window = try XCTUnwrap(controller.window)
            settings.showTopFilename = false
            XCTAssertEqual(window.titleVisibility, .hidden)
            XCTAssertEqual(window.title, "static.jpg")
            settings.showTopFilename = true
            XCTAssertEqual(window.titleVisibility, .visible)
            settings.sortDirection = .descending
            try await waitUntil { viewer.session.items.first?.displayName == "static.png" }
            XCTAssertEqual(viewer.session.currentItem?.displayName, "static.jpg")
        }
    }
}

private actor HeldScanner: FolderDirectoryScanning {
    private var released = false
    func resume() { released = true }

    func scan(directory: URL, excludingExtensions: Set<String>, includingURL: URL?) async throws -> [FolderItem] {
        let deadline = Date().addingTimeInterval(6)
        while !released && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return try await FolderScanner().scan(directory: directory, excludingExtensions: excludingExtensions,
                                              includingURL: includingURL)
    }
}

/// Holds a real decoded page even after cancellation, as a non-cooperative decoder can.
@MainActor
private final class ControlledPageDecoder: ImageDecoding {
    private let failPage: Bool
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var didReturnPage = false
    var hasPendingPage: Bool { pending != nil }

    init(failPage: Bool = false) { self.failPage = failPage }

    func releasePage() {
        pending?.resume()
        pending = nil
    }

    func inspect(_ url: URL) async throws -> ImageDescriptor { try await ImageIODecoder().inspect(url) }

    func decodeFirstDisplayableFrame(_ url: URL, target: DecodeTarget) async throws -> DecodedImageHead {
        let head = try await ImageIODecoder().decodeFirstDisplayableFrame(url, target: target)
        if target.pageIndex != 0 {
            if failPage { throw ImageDecodeError.noDisplayableImage }
            await withCheckedContinuation { pending = $0 }
            didReturnPage = true
        }
        return head
    }

    nonisolated func decodeRemainingFrames(_ url: URL, descriptor: ImageDescriptor) -> AsyncThrowingStream<DecodedFrame, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
