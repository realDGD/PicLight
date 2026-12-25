import AppKit
import ImageIO
import QuartzCore

/// Owns one viewer: canvas, hover chrome, drawer, minimap, decode pipeline and
/// command handling. Hover UI lives inside this single window.
@MainActor
public final class ViewerViewController: NSViewController, ViewerCommandHandling {
    public let session = FolderSession()
    public let viewerState = ViewerState()

    public var onTitleChanged: ((String?) -> Void)?
    /// The picture's pixel size, for the titlebar's trailing readout.
    public var onSizeReadoutChanged: ((String) -> Void)?
    /// Reports the decoded descriptor so the window can apply the configured
    /// window-sizing policy (for example sizing the window to the image).
    public var onDescriptorAvailable: ((ImageDescriptor) -> Void)?

    private let rootView = ViewerRootView()
    /// Which mode the viewer is presenting. The two are separate hierarchies: the image mode's
    /// chrome (canvas, dock, HUD, navigation, drawer) is one set of views, the folder browser's
    /// (toolbar, tree, gallery) is another, and only one of the two is in the tree at a time. They
    /// share the folder session, the sort order and the thumbnail cache, and nothing else.
    public enum ViewerMode: Equatable, Sendable {
        case image
        case folderBrowser
    }

    public private(set) var viewerMode: ViewerMode = .image
    /// The folder browser, built on demand: a viewer that never opens it never pays for it.
    private var folderBrowser: FolderBrowserViewController?
    private let emptyState = EmptyStateView()
    private let canvas = ImageCanvasView()
    private let toolDock = ViewerToolDockView()
    private let infoCard = ImageInfoCardView()
    /// The auto-hiding previous/next controls. An overlay on the canvas.
    private let floatingNavigation = FloatingNavigationView()
    /// Hosts the folder browser. Empty until the mode is first entered.
    private let folderBrowserContainer = NSView()
    private let drawer = ThumbnailDrawerView(style: .drawer)
    private let minimap = NavigatorView()
    private let errorLabel = NSTextField(labelWithString: "")

    private let coordinator: DecodeCoordinator
    /// Native-detail tiles: the backend that turns "the proxy is out of resolution here"
    /// into real source pixels (spec §4.1, §16).
    let nativeDetail: NativeDetailScheduler
    private var detailWorkItem: DispatchWorkItem?
    private var detailPlan: NativeTilePlan?
    private var detailSource: URL?
    /// Cached per source: opening a file to ask the question is cheap, but not per frame.
    private var detailCapability: [String: Bool] = [:]
    /// The decode a level upgrade has already started, so a second evaluation cannot start
    /// the same work again while it runs (ImageIO ignores cancellation, so a redundant
    /// start is not free — it is a second full decode).
    private var inFlightLevel: DecodeLevel?
    private let thumbnails: ThumbnailPipeline
    private let probe: DimensionProbing
    private(set) var thumbnailRequestCount = 0
    private let watcher = FolderWatcher()
    private let fileWatcher = FolderWatcher()
    private var watchedFile: ViewerSource?
    private var appliedSortKey: ImageSortKey?
    private var appliedSortDirection: SortDirection?
    private var sortTask: Task<Void, Never>?
    var folderAccessStore: FolderAccessStore = .shared
    var folderScanner: any FolderDirectoryScanning = FolderScanner()
    private let folderAccessBanner = FolderAccessBannerView()
    private(set) var folderReadFailure: FolderReadFailure?
    private enum FolderSelection { case file(URL), first, preserve }
    private var failedFolderRequest: (directory: URL, selection: FolderSelection, generation: Int)?
    private var permissionPromptShown = false
    private var folderRequestsEnabled = true
    private var directlyOpenedFile: URL?
    private var pendingDirectOpenURL: URL?
    private var appliedExcludedExtensions: Set<String> = []
    private var appliedDockDisplayPolicy: ChromeDisplayPolicy?
    private var thumbnailCacheGeneration: UInt64 = 0

    private var chrome = ViewerChromeModel()
    private var chromeTimer: Timer?
    private var animationTimer: Timer?
    private var animationDisplayLink: CADisplayLink?
    private let animationRefreshTarget = AnimationRefreshTarget()
    private var animationClock = AnimationMediaClock()
    private var animationTimeline: AnimationTimeline?
    private var animationBuffer: AnimationFrameBuffer?
    private var animationLastSequence = -1
    private var animationClockStarted = false
    private var animationCompleted = false
    private var decodeRequestGeneration = 0
    var animationDiagnostics: AnimationFrameBuffer.Diagnostics? { animationBuffer?.diagnostics }
    var animationTraceForTesting: AnimationFrameBuffer.TraceSnapshot? { animationBuffer?.traceSnapshot }

    deinit { animationBuffer?.stop() }
    private var drawerWidthConstraint: NSLayoutConstraint?
    private var drawerTopConstraint: NSLayoutConstraint?
    private weak var drawerLayoutWindow: NSWindow?
    // Canvas leading is switched when the drawer is pinned, so every consumer of
    // canvas bounds (fit, zoom, navigator, dock, info card) sees the real area.
    private var canvasLeadingToRoot: NSLayoutConstraint?
    private var canvasLeadingToDrawer: NSLayoutConstraint?
    private var infoCardHeightConstraint: NSLayoutConstraint?
    private var minimapSizeConstraints: [NSLayoutConstraint] = []
    private var isDrawerReservingSpace = false
    private var isInfoCardVisible = false
    private var infoCardSuppressed = false
    private var pendingDirection: NavigationDirection = .unknown
    private var pendingPageIndex: Int?
    private var navigatorPreviewTask: Task<Void, Never>?
    /// Level of the bitmap currently published, so a resize can tell whether the
    /// canvas has outgrown it. Reset with the image.
    private var displayedLevel: DecodeLevel = .native
    private var resizeUpgradeWorkItem: DispatchWorkItem?
    private var loadState: ViewerLoadState = .empty
    private var gallerySelection: ViewerSource?

    /// Whether this viewer has a picture to show: on screen, or on its way. An empty viewer is a
    /// placeholder — the window the app opens with — and that is what decides where a newly opened file
    /// goes.
    var isShowingPicture: Bool {
        viewerState.currentImage != nil || loadState.isLoading
    }

    public private(set) var settings = AppSettings.shared

    /// The decoder and thumbnail pipeline are injectable so tests can drive the
    /// real viewer with a counting or deliberately slow implementation.
    public init(decoder: ImageDecoding = ImageIODecoder(),
                thumbnails: ThumbnailPipeline = ThumbnailCacheService.shared.makePipeline(),
                probe: DimensionProbing = DimensionProbe(),
                nativeDetail: NativeDetailScheduler = NativeDetailScheduler()) {
        // One probe instance is shared with the coordinator so the drawer's
        // oversized decision and the preload decision cannot disagree, and so both
        // reuse a single dimension cache.
        self.coordinator = DecodeCoordinator(decoder: decoder, probe: probe)
        self.thumbnails = thumbnails
        self.probe = probe
        self.nativeDetail = nativeDetail
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Test-facing view of decode work in flight.
    var coordinatorDiagnostics: CoordinatorDiagnostics {
        get async { CoordinatorDiagnostics(activeTaskCount: await coordinator.activeTaskCount) }
    }

    struct CoordinatorDiagnostics {
        let activeTaskCount: Int
    }

    /// Chrome views by name, for hit-testing and layering tests.
    var chromeViewsForTesting: [String: NSView] {
        ["drawer": drawer, "minimap": minimap,
         "floatingNavigation": floatingNavigation,
         "canvas": canvas, "emptyState": emptyState,
         "toolDock": toolDock, "infoCard": infoCard]
    }

    /// Chrome that participates in hover/idle visibility (the titlebar does not:
    /// it is AppKit's and always visible).
    static let hoverChromeNames: Set<String> = ["drawer", "minimap", "toolDock",
                                                "floatingNavigation"]
    /// Usable canvas width the window's minimum size must leave.
    static let minimumCanvasWidth: CGFloat = 320
    /// Breathing room between the tool dock and the canvas edges.
    static let dockCanvasMargin: CGFloat = 28

    /// Re-applies the current hover state without inventing pointer movement.
    func applyChromeVisibilityForTesting() {
        applyChromeVisibility()
    }

    /// The empty-state wording currently in use, or `nil` when it is hidden.
    var emptyStateReasonForTesting: EmptyStateView.Reason? {
        emptyState.isHidden ? nil : emptyState.reason
    }

    /// Sets the canvas viewport directly, for layout tests that need a specific
    /// zoom and focal point.
    var canvasViewportForTesting: ViewportState {
        get { canvas.viewport }
        set { canvas.viewport = newValue; viewerState.viewport = newValue }
    }

    /// Navigator internals, for diagnostics.
    func debugNavigatorReport() {
        print("DIAG   navigator hidden=\(minimap.isHidden) hasPreview=\(minimap.hasPreviewImage) "
            + "previewSize=\(minimap.previewPixelSize) generations=\(minimap.previewGenerationCount) "
            + "normalized=\(minimap.visibleNormalizedRect) hasPath=\(minimap.viewportOverlayLayer.path != nil) "
            + "bounds=\(minimap.bounds.size) canvasPixels=\(canvas.imagePixelSize)")
    }

    /// Reports the drawer's state so the window can reflect it.
    public var onDrawerOpenChanged: ((Bool) -> Void)?

    /// Opens or closes the drawer. This is the drawer's only entry point: the titlebar button,
    /// the dock's sidebar control and the `缩略图抽屉` command all land here, and no pointer
    /// position can change it.
    public func setDrawerOpen(_ open: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        chrome.setDrawerOpen(open, at: now)
        // An open left column keeps the titlebar and shows it: the column's control lives there, and
        // a bar that hid while the column was open left a column with no visible way to close it.
        chrome.titlebar.setBlocked(.leftColumnOpen, open, at: now)
        if open { chrome.titlebar.reveal() }
        chrome.update(at: now)
        applyChromeVisibility()
        applyTitlebarVisibility()
        onDrawerOpenChanged?(chrome.drawerOpen)
        onLeftColumnChanged?(chrome.drawerOpen)
    }

    public func toggleDrawer() {
        setDrawerOpen(!chrome.drawerOpen)
    }

    /// Whether the drawer is open, immersive mode aside.
    public var isDrawerOpen: Bool { chrome.drawerOpen }

    func toggleDrawerForTesting() {
        toggleDrawer()
    }

    /// Pins the tool dock open, or hands it back to the auto-hide rules.
    ///
    /// Pinning in automatic mode is local to this window.
    public func setToolDockPinned(_ pinned: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        if !pinned, settings.dockDisplayPolicy == .alwaysVisible {
            settings.dockDisplayPolicy = .automatic
        }
        chrome.toolDock.setPinned(pinned, at: now)
        toolDock.setPinned(pinned)
        chrome.update(at: now)
        applyChromeVisibility()
    }

    public func toggleToolDockPinned() {
        setToolDockPinned(!chrome.toolDock.pinned)
    }

    /// Whether the tool dock is currently held open.
    public var isToolDockPinned: Bool { chrome.toolDock.pinned }

    func toggleToolDockPinForTesting() {
        toggleToolDockPinned()
    }

    public override func loadView() {
        rootView.frame = NSRect(x: 0, y: 0, width: 960, height: 680)
        rootView.wantsLayer = true
        let root = rootView
        view = root
        root.canvas = canvas

        canvas.translatesAutoresizingMaskIntoConstraints = false
        toolDock.translatesAutoresizingMaskIntoConstraints = false
        infoCard.translatesAutoresizingMaskIntoConstraints = false
        drawer.translatesAutoresizingMaskIntoConstraints = false
        minimap.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        floatingNavigation.translatesAutoresizingMaskIntoConstraints = false
        folderBrowserContainer.translatesAutoresizingMaskIntoConstraints = false
        folderBrowserContainer.isHidden = true
        folderAccessBanner.translatesAutoresizingMaskIntoConstraints = false

        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        // The empty window's first frame must not fade away fully visible image chrome.
        for surface in [drawer, minimap, toolDock, infoCard] as [NSView] {
            surface.isHidden = true
            surface.alphaValue = 0
        }

        root.addSubview(canvas)
        root.addSubview(emptyState)
        root.addSubview(errorLabel)
        root.addSubview(drawer)
        root.addSubview(minimap)
        root.addSubview(toolDock)
        root.addSubview(infoCard)
        // Added last so it sits above the canvas; it is an overlay and the canvas is never
        // constrained to it, so it cannot move the image geometry.
        root.addSubview(floatingNavigation)
        // The folder browser's container is a sibling of the image mode's views, not a child of
        // them: switching modes shows one hierarchy and hides the other.
        root.addSubview(folderBrowserContainer)
        // Shared recovery UI stays visible in both browsing modes without changing canvas layout.
        root.addSubview(folderAccessBanner)
        folderAccessBanner.onChoose = { [weak self] in self?.chooseFolderAccess() }
        folderAccessBanner.onRetry = { [weak self] in self?.retryFolderAccess() }

        let minimapWidth = minimap.widthAnchor.constraint(
            equalToConstant: NavigatorView.defaultSize.width)
        let minimapHeight = minimap.heightAnchor.constraint(
            equalToConstant: NavigatorView.defaultSize.height)
        minimapSizeConstraints = [minimapWidth, minimapHeight]

        let drawerWidth = drawer.widthAnchor.constraint(equalToConstant: ThumbnailDrawerView.minimumWidth)
        drawerWidthConstraint = drawerWidth
        let drawerTop = drawer.topAnchor.constraint(equalTo: root.topAnchor)
        drawerTopConstraint = drawerTop
        let canvasLeadingToRoot = canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        let canvasLeadingToDrawer = canvas.leadingAnchor.constraint(equalTo: drawer.trailingAnchor)
        self.canvasLeadingToRoot = canvasLeadingToRoot
        self.canvasLeadingToDrawer = canvasLeadingToDrawer

        NSLayoutConstraint.activate([
            canvasLeadingToRoot,
            minimapWidth,
            minimapHeight,
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: root.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            emptyState.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: root.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            errorLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),

            // The bottom cluster is anchored to the canvas, so pinning the drawer
            // moves it with the image instead of leaving it off-centre.

            drawer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            drawerTop,
            drawer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            drawerWidth,

            // Anchored by its trailing and bottom edges, so following the image
            // aspect grows the navigator up and to the left, never off the corner.
            minimap.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -14),
            minimap.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -34),

            toolDock.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            toolDock.bottomAnchor.constraint(equalTo: canvas.bottomAnchor,
                                             constant: -ViewerToolDockView.bottomInset),

            infoCard.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 14),
            // Lower-left of the image area, where it has always been: the readout it used to sit above
            // (the bottom info bar) is gone, so it anchors to the canvas itself.
            infoCard.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -8),
            infoCard.widthAnchor.constraint(lessThanOrEqualToConstant: ImageInfoCardView.maximumWidth),

            // The navigation overlay is *anchored to* the canvas on every side, and nothing anchors
            // the canvas to it. That is what keeps the controls at the vertical centre of the image
            // area rather than of the window, makes the left control follow the canvas's left edge
            // when a pinned drawer has taken its width, and guarantees that showing or hiding them
            // cannot move, fit, zoom or re-centre the picture.
            floatingNavigation.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            floatingNavigation.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            floatingNavigation.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            floatingNavigation.heightAnchor.constraint(
                equalToConstant: FloatingNavigationView.buttonSize),

            folderAccessBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            folderAccessBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            folderAccessBanner.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -80),

            folderBrowserContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            folderBrowserContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            folderBrowserContainer.topAnchor.constraint(equalTo: root.topAnchor),
            folderBrowserContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        // The card grows with its content up to a fraction of the canvas.
        infoCardHeightConstraint = infoCard.heightAnchor.constraint(equalToConstant: 0)

        configureCallbacks()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        session.onLocalSortChanged = { [weak self] in self?.reloadWithCurrentSort() }
        session.onItemsChanged = { [weak self] in
            guard let self else { return }
            // Before the drawer is rebuilt: a thumbnail of a file that is gone, or of bytes the file
            // no longer has, must not be handed to the cells that are about to be created.
            self.pruneThumbnailCache()
            self.rebuildDrawer()
            self.refreshTitlebarReadout()
            // The gallery draws the same list, so a change to it has to reach the grid — or the grid
            // shows one list while the session holds another, and a click in a cell opens the file
            // that happens to share its index. A hidden gallery is not rebuilt: it reads the session
            // when it is next entered, and rebuilding a view nobody can see is work whose only
            // effect would be to steal a scroll position.
            if self.folderRequestsEnabled && self.viewerMode == .folderBrowser {
                self.folderBrowser?.reload(self.session.lastChangeReason == .sort ? .userReorder : .passive)
            }
            // The file on screen may have been replaced at its path while the list was rescanned.
            self.showCurrentItemIfNeeded(revealSelection: false)
        }
        session.onCurrentChanged = { [weak self] in
            guard let self else { return }
            let reason = self.session.lastChangeReason
            self.showCurrentItemIfNeeded(revealSelection: reason.revealsSelection)
            // The gallery shows the same index: a move made from the image mode's keyboard, or by a
            // delete, has to move the highlight too — and its viewport, when the user is the one who
            // moved.
            self.folderBrowser?.syncSelectionFromSession(reveal: reason.revealsSelection)
        }
        applySettings()
        NotificationCenter.default.addObserver(self, selector: #selector(folderAccessChanged(_:)),
                                               name: FolderAccessStore.didChangeNotification, object: folderAccessStore)
        NotificationCenter.default.addObserver(self, selector: #selector(clearLocalThumbnailCache),
                                               name: ThumbnailCacheService.didClearNotification, object: ThumbnailCacheService.shared)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)),
                                               name: AppSettings.didChangeNotification, object: nil)
    }

    @objc private func settingsChanged(_ notification: Notification) {
        if folderRequestsEnabled { applySettings() }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        refreshEmptyState()
        applyChromeVisibility()
        startChromeTimer()
        if let window = view.window {
            window.acceptsMouseMovedEvents = true
            applyAppearance()
        }
    }

    // MARK: - Wiring

    // MARK: - Context menu

    // MARK: - Viewer modes

    /// Enters the folder browser. The image mode's views go away as a group; the browser's appear.
    /// Nothing about the image is decoded again on the way in or out — the viewport and the decoded
    /// bitmap stay exactly where they were.
    public func enterFolderBrowser() {
        guard viewerMode != .folderBrowser, let browser = makeFolderBrowser() else { return }
        viewerMode = .folderBrowser
        gallerySelection = session.currentItem.map { ViewerSource($0.url) }
        // The browser is a working mode with its own top bar: the window merges that bar into the
        // titlebar strip — one row, the browser's toolbar with the traffic lights and the drawer
        // button in it — and the bar never auto-hides while the browser is up. The toolbar keeps
        // clear of those controls, which is what the leading inset is for.
        isFolderBrowserPinningTitlebar = true
        applyTitlebarMode()
        (view.window as? ViewerWindow)?.isTopBarMergedWithContent = true
        browser.view.setToolbarLeadingInset(Self.mergedToolbarLeadingInset)
        alignBrowserToolbarWithTitlebar()
        // Entering is a navigation: the grid starts at the selected item and the tree shows the
        // folder being browsed.
        browser.reload(.navigation)
        folderBrowserContainer.isHidden = false
        setImageModeViewsHidden(true)
        // The left-column button follows the mode: in the browser it opens and closes the folder
        // tree, which is this mode's left column.
        onLeftColumnChanged?(isFolderTreeSidebarVisible)
        view.window?.makeFirstResponder(browser.view.gallery)
        GestureTrace.note("enterFolderBrowser responder=\(String(describing: view.window?.firstResponder))")
    }

    /// Room the browser's toolbar leaves for the native controls in the merged top row: the traffic
    /// lights (9…69 in window coordinates) plus the drawer button beside them (78…108) plus a gap.
    static let mergedToolbarLeadingInset: CGFloat = 120

    /// Centres the browser's toolbar controls on the titlebar's own centre line — the line the
    /// traffic lights and the left-column button sit on in the merged row.
    private func alignBrowserToolbarWithTitlebar() {
        guard let window = view.window else { return }
        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        folderBrowser?.view.alignToolbarContent(withTitlebarHeight: titlebarHeight)
    }

    /// Whether the browser's folder-tree sidebar — this mode's left column — is showing.
    var isFolderTreeSidebarVisible: Bool { folderBrowser?.view.isSidebarVisible ?? false }

    /// The titlebar's left-column button, routed by mode: the folder tree while the browser is up,
    /// the thumbnail drawer in the image mode. One button, the left column of whichever mode is
    /// showing — the drawer itself is not this mode's column.
    public func toggleLeftColumn() {
        if viewerMode == .folderBrowser {
            let visible = isFolderTreeSidebarVisible
            folderBrowser?.view.setSidebarVisible(!visible)
            onLeftColumnChanged?(!visible)
        } else {
            toggleDrawer()
        }
    }

    /// Fired when the left column this window is showing opens or closes, so the titlebar button
    /// renders the state of whichever column is in force.
    public var onLeftColumnChanged: ((Bool) -> Void)?

    /// Leaves the folder browser and returns to the image. The selected image is whatever the
    /// browser left in the session, so it comes back on screen; the viewport is untouched.
    public func leaveFolderBrowser() {
        guard viewerMode == .folderBrowser else { return }
        viewerMode = .image
        gallerySelection = nil
        isFolderBrowserPinningTitlebar = false
        (view.window as? ViewerWindow)?.isTopBarMergedWithContent = false
        folderBrowser?.view.setToolbarLeadingInset(0)
        folderBrowser?.view.alignToolbarContent(withTitlebarHeight: 0)
        applyTitlebarMode()
        folderBrowser?.teardown()
        folderBrowserContainer.isHidden = true
        setImageModeViewsHidden(false)
        applyChromeVisibility()
        // The button goes back to being the image mode's drawer control.
        onLeftColumnChanged?(isDrawerOpen)
        // The session's current item may have moved while the gallery was up; showing it is the
        // one decode this transition can cause, and only when the selection actually changed.
        // Anything else — coming back to the same file — leaves the decoded bitmap alone, which
        // is what makes entering and leaving the browser free.
        showCurrentItemIfNeeded()
        view.window?.makeFirstResponder(canvas)
        GestureTrace.note("leaveFolderBrowser key=\(view.window?.isKeyWindow ?? false) "
                          + "responder=\(String(describing: view.window?.firstResponder)) "
                          + "canvasHidden=\(canvas.isHidden) metal=\(canvas.isUsingMetalForCurrentImage)")
    }

    private func makeFolderBrowser() -> FolderBrowserViewController? {
        if let folderBrowser { return folderBrowser }
        let browser = FolderBrowserViewController(host: self)
        folderBrowser = browser
        let browserView = browser.view
        browserView.translatesAutoresizingMaskIntoConstraints = false
        folderBrowserContainer.addSubview(browserView)
        NSLayoutConstraint.activate([
            browserView.leadingAnchor.constraint(equalTo: folderBrowserContainer.leadingAnchor),
            browserView.trailingAnchor.constraint(equalTo: folderBrowserContainer.trailingAnchor),
            browserView.topAnchor.constraint(equalTo: folderBrowserContainer.topAnchor),
            browserView.bottomAnchor.constraint(equalTo: folderBrowserContainer.bottomAnchor),
        ])
        return browser
    }

    /// Hides or shows every view that belongs to image mode. One list, so a view added to image
    /// mode later cannot be forgotten here and float over the gallery.
    private func setImageModeViewsHidden(_ hidden: Bool) {
        if hidden { endMinimapInteraction() }
        for chrome in [canvas as NSView, emptyState, errorLabel, drawer, minimap,
                       toolDock, infoCard, floatingNavigation] {
            chrome.isHidden = hidden
        }
        guard !hidden else { return }
        // Coming back is not the same as showing everything: the empty state and the error label have
        // their own reasons to be on screen, and forcing them visible left the empty state unhidden at
        // alpha 0 — an invisible overlay over the whole window that took every gesture (see
        // `EmptyStateView.hitTest`). Ask their own logic instead.
        refreshEmptyState()
        errorLabel.isHidden = (viewerState.errorMessage ?? "").isEmpty
    }

    /// Whether image mode's views are off screen because the browser is up.
    var isImageModeHidden: Bool { viewerMode == .folderBrowser }

    /// The browser's layout and thumbnail size. Per window and per session rather than an app
    /// preference: they describe what this window is showing, not how the app should behave.
    private var galleryLayoutKindStorage: GalleryLayoutKind = .uniformGrid
    private var galleryThumbnailSizeStorage: CGFloat = GalleryLayout.defaultThumbnailSize
    /// In-flight gallery thumbnails, so leaving the browser cancels work nobody is waiting for.
    private var galleryThumbnailTasks: [String: Task<Void, Never>] = [:]
    private var galleryThumbnailRequestIDs: [String: UUID] = [:]
    /// Set when the user moves the viewport, cleared by each load and each publish. See
    /// `refreshCanvas()`: it is what keeps a pinch made during a slow decode from being undone.
    private var userMovedViewportWhileLoading = false
    /// Shows the session's current item, decoding again only when the file on screen is not it.
    ///
    /// Both directions matter. A republish that only added metadata (the dimension probe) or a
    /// re-sort that moved the *same* file must not decode again: that resets a multi-page document
    /// to its first page and throws away the viewport for a picture that has not changed. A
    /// *replacement* at the same path must decode again: the bytes on screen are not the file's
    /// bytes any more.
    /// - Parameter revealSelection: whether the drawer may scroll the selection into sight. It is
    ///   driven by the session's change reason, so a rescan that shifts an index does not move the
    ///   drawer under the pointer.
    private func showCurrentItemIfNeeded(revealSelection: Bool = false) {
        guard folderRequestsEnabled else { return }
        guard let item = session.currentItem else {
            watchSelectedFile(nil)
            // Nothing is current: whatever is on screen belongs to a list that is gone, and the
            // empty state has to be rendered for *this* situation — a fresh launch and a folder
            // with no images read differently, and only the load path knows which one this is.
            loadCurrentImage()
            return
        }
        let source = ViewerSource(item.url)
        watchSelectedFile(source)
        if viewerMode == .folderBrowser {
            gallerySelection = source
            // The hidden canvas has already been cleared. There is no decoder to stop
            // on subsequent selections or metadata updates.
            if loadState == .empty { return }
        }
        if loadState.resolved == source || loadState == .loading(source) {
            drawer.setCurrentIndex(session.currentIndex)
            if revealSelection { drawer.scrollCurrentIntoView() }
            refreshTitlebarReadout()
            return
        }
        loadCurrentImage()
        if revealSelection { drawer.scrollCurrentIntoView() }
    }

    /// The folder browser, for tests and the acceptance runner.
    var folderBrowserForTesting: FolderBrowserViewController? { folderBrowser }
    var folderBrowserContainerForTesting: NSView { folderBrowserContainer }

    /// The canvas's right-click menu. Built from the declared item list, with one target and one
    /// action for every command in it.
    func canvasContextMenu() -> NSMenu {
        let availability = CanvasContextMenu.Availability(
            hasImage: viewerState.currentImage != nil,
            canGoPrevious: session.canGoPrevious,
            canGoNext: session.canGoNext,
            hasMultiplePages: viewerState.isMultiPage)
        let menu = CanvasContextMenu.build(availability, target: self,
                                           commandAction: #selector(performContextMenuCommand(_:)),
                                           copyAction: #selector(performContextMenuCommand(_:)))
        // Titles that depend on the state they change say what the click will do.
        for entry in menu.items {
            guard let raw = entry.representedObject as? String,
                  let command = ViewerCommand(rawValue: raw) else { continue }
            if command == .moveToTrash || command == .copyImage {
                entry.isEnabled = isCommandAvailable(command)
            }
            entry.title = CanvasContextMenu.title(for: command, drawerOpen: isDrawerOpen,
                                                  infoVisible: isInfoCardVisible)
        }
        return menu
    }

    /// The single action every context-menu entry routes through. The command then goes to the same
    /// `perform` the dock, the main menu and the shortcuts use.
    @objc func performContextMenuCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let command = ViewerCommand(rawValue: raw) else { return }
        perform(command)
    }

    /// Copy, bounded. No decode happens here: the pasteboard carries the file URL for the original
    /// and a lazily-produced TIFF of the bitmap already on screen. See `ImagePasteboardWriter` for
    /// why both are placed rather than one being presented as the other.
    @discardableResult
    func copyImageToPasteboard(to pasteboard: NSPasteboard = .general) -> Bool {
        guard isCommandAvailable(.copyImage), let item = session.currentItem else { return false }
        let image = canvas.animationFrame == nil ? viewerState.currentImage : canvas.animationFrame?.bitmapForCopy()
        guard let image else { return false }
        copyCount += 1
        return ImagePasteboardWriter.write(fileURL: item.url, image: image, to: pasteboard)
    }

    /// How many times a copy was performed, for the acceptance runner.
    private(set) var copyCount = 0

    private func configureCallbacks() {
        canvas.contextMenuProvider = { [weak self] in self?.canvasContextMenu() }
        floatingNavigation.onPrevious = { [weak self] in self?.perform(.previousImage) }
        floatingNavigation.onNext = { [weak self] in self?.perform(.nextImage) }

        // Pointer tracking lives on the root view alone, so hover works no matter
        // which subview is on top and hidden chrome cannot swallow it.
        rootView.onPointerMoved = { [weak self] point in
            self?.handlePointer(atRootPoint: point)
        }
        rootView.onPointerExited = { [weak self] in
            guard let self else { return }
            let now = Date().timeIntervalSinceReferenceDate
            self.chrome.setMinimapEngaged(self.minimap.isDraggingViewport, at: now)
            self.chrome.toolDock.setPointer(inZone: false, at: now)
            self.chrome.navigation.setPointer(previousSide: false, nextSide: false, at: now)
            self.chrome.navigation.pointerOnPrevious = false
            self.chrome.navigation.pointerOnNext = false
            self.chrome.titlebar.setPointer(inTrafficLightsZone: false,
                                             inTitlebarZone: false, at: now)
            self.chrome.update(at: now)
            self.applyChromeVisibility()
        }

        emptyState.onOpenRequested = {
            NSApp.sendAction(#selector(AppDelegate.openDocument(_:)), to: nil, from: nil)
        }
        emptyState.onFilesDropped = { urls in
            AppEnvironment.shared.fileOpener.open(urls: urls)
        }

        canvas.onNavigate = { [weak self] delta in
            guard let self else { return }
            self.pendingDirection = delta > 0 ? .forward : .backward
            self.perform(delta > 0 ? .nextImage : .previousImage)
        }
        // A zoom somebody asked for while a picture is still decoding must survive its arrival: the
        // fit the new picture requests is for a picture nobody has touched yet.
        canvas.onUserViewportChange = { [weak self] in
            guard let self else { return }
            self.userMovedViewportWhileLoading = true
            // Panning shares the navigator's idle timer without triggering a level upgrade.
            if self.canvas.viewport.isZoomedIn {
                self.chrome.zoomActivity(at: Date().timeIntervalSinceReferenceDate)
            }
        }
        canvas.onViewportChange = { [weak self] viewport in
            guard let self else { return }
            self.viewerState.viewport = viewport
            self.refreshMinimap()
            self.refreshTitlebarReadout()
            // Pan moves the tile window; it never re-evaluates the whole-image level.
            self.scheduleNativeDetailUpdate()
        }
        canvas.onZoomChanged = { [weak self] in
            guard let self else { return }
            let now = Date().timeIntervalSinceReferenceDate
            self.chrome.zoomActivity(at: now)
            self.chrome.setZoomedIn(self.canvas.viewport.isZoomedIn, at: now)
            self.refreshMinimap()
            self.scheduleNativeDetailUpdate()
            // Zooming in is the other way a bitmap becomes undersampled (§9.5), so the
            // same debounced check runs here: sharpening past the 1.5× headroom costs
            // one bounded decode, which is why it waits for the gesture to settle.
            self.scheduleLevelUpgrade()
        }
        canvas.onPointerActivity = { [weak self] in
            guard let self else { return }
            let now = Date().timeIntervalSinceReferenceDate
            self.chrome.pointerMoved(at: now)
        }
        canvas.onDoubleClickAction = { [weak self] in
            guard let self else { return }
            switch self.settings.doubleClickMode {
            case .toggleImmersive: self.perform(.toggleImmersive)
            case .closeWindow: self.perform(.close)
            case .toggleFullScreen: self.perform(.toggleFullScreen)
            case .folderBrowser: self.enterFolderBrowser()
            case .none, .fitDoubleFit, .actualPixels: break
            }
        }
        canvas.onGeometryChange = { [weak self] in
            self?.scheduleLevelUpgrade()
            self?.scheduleNativeDetailUpdate()
        }
        Task { [weak self, nativeDetail] in
            await nativeDetail.setOnTile { [weak self] _ in
                Task { @MainActor in self?.nativeTileArrived() }
            }
        }

        toolDock.onCommand = { [weak self] command in
            self?.perform(command)
        }
        // The dock reports the click; the visibility model owns the state, so the
        // pin cannot disagree with the hover and immersive rules.
        toolDock.onPinChanged = { [weak self] pinned in
            self?.setToolDockPinned(pinned)
        }
        infoCard.onClose = { [weak self] in
            self?.setInfoCardVisible(false)
        }
        drawer.onSelect = { [weak self] index in
            guard let self else { return }
            self.pendingDirection = index > (self.session.currentIndex ?? 0) ? .forward : .backward
            self.session.select(index: index)
        }

        minimap.onInteractionChanged = { [weak self] engaged in
            guard let self else { return }
            self.chrome.setMinimapEngaged(engaged, at: Date().timeIntervalSinceReferenceDate)
            if engaged && !self.chrome.minimapVisible { self.tickChrome() }
        }
        minimap.onCenterRequested = { [weak self] center in
            guard let self, self.viewerMode == .image, self.chrome.minimapVisible else { return }
            self.canvas.noteUserViewportChange()
            var viewport = self.canvas.viewport
            viewport.normalizedCenter = center
            viewport.clampCenter(imagePixels: self.canvas.imagePixelSize, viewPoints: self.canvas.bounds.size,
                                 backingScale: self.canvas.backingScale)
            self.canvas.viewport = viewport
        }

        viewerState.onImageChanged = { [weak self] in
            self?.refreshCanvas()
        }
        viewerState.onPlaybackChanged = { [weak self] in
            self?.synchronizeAnimationPlayback()
            self?.refreshPlaybackChrome()
        }
    }

    public func applySettings() {
        let settings = AppSettings.shared
        self.settings = settings
        if appliedSortKey != settings.sortKey || appliedSortDirection != settings.sortDirection {
            appliedSortKey = settings.sortKey
            appliedSortDirection = settings.sortDirection
            if session.finderOrder == nil { reloadWithCurrentSort() }
        }
        applyTitlebarMode()
        toolDock.applySurface(settings.dockSurface)
        canvas.wheelMode = settings.wheelMode
        canvas.wheelPanDirection = settings.wheelPanDirection
        canvas.swipeMode = settings.swipeMode
        canvas.doubleClickMode = settings.doubleClickMode
        canvas.wheelZoomSensitivity = CGFloat(settings.wheelZoomSensitivity)
        session.loopBrowsing = settings.loopBrowsing
        let now = Date().timeIntervalSinceReferenceDate
        if appliedDockDisplayPolicy != settings.dockDisplayPolicy {
            appliedDockDisplayPolicy = settings.dockDisplayPolicy
            chrome.toolDock.displayPolicy = settings.dockDisplayPolicy
            chrome.toolDock.setPinned(settings.dockDisplayPolicy == .alwaysVisible, at: now)
            toolDock.setPinned(settings.dockDisplayPolicy == .alwaysVisible)
        }
        chrome.navigation.setDisplayPolicy(settings.navigationDisplayPolicy, at: now)
        chrome.hideMinimap = settings.hideMinimap
        syncChromePresence()
        chrome.update(at: now)
        applyChromeVisibility()
        if appliedExcludedExtensions != settings.excludedExtensions {
            appliedExcludedExtensions = settings.excludedExtensions
            if let directory = session.directory {
                let generation = beginFolderRequest(directory)
                Task { [weak self] in
                    await self?.readFolder(directory, generation: generation, selection: .preserve)
                }
            }
        }
        canvas.backgroundColor = settings.appearance.canvasBackground
        // Drawer filenames are always shown, and there is no preference left to read: the
        // setting was removed from `AppSettings` outright, so a value left in the defaults by an
        // older build cannot reach the drawer even by accident.
        applyAppearance()
        refreshTitlebarReadout()
    }

    private func applyAppearance() {
        guard let window = view.window else { return }
        // Follow System leaves `NSApp.appearance` alone.
        window.appearance = settings.appearance.nsAppearance
    }

    // MARK: - Folder session

    private var needsFinderOrder = false

    public func open(url: URL, inheritFinderOrder: Bool = false) {
        session.finderOrder = nil
        needsFinderOrder = inheritFinderOrder
        folderRequestsEnabled = true
        // Scanning resolves symlinks, so the directory is canonicalized once here
        // to keep the opened file and the scanned items speaking the same path
        // spelling (`/tmp` versus `/private/tmp`, symlinked folders).
        let directory = folderAccessStore.directoryForOpening(url.deletingLastPathComponent())
        let canonicalURL = directory.appendingPathComponent(url.lastPathComponent)
        directlyOpenedFile = canonicalURL
        pendingDirectOpenURL = canonicalURL
        let generation = beginFolderRequest(directory)
        clearFolderReadFailure()
        if session.currentItem?.url != canonicalURL { session.setItems([], reason: .navigation) }
        if viewerMode == .folderBrowser { leaveFolderBrowser() }
        Task { [weak self] in
            await self?.readFolder(directory, generation: generation, selection: .file(canonicalURL))
        }
    }

    /// Starts a folder generation and stops the old watcher. The new watcher
    /// is opened only after saved access has been restored and preflight passes.
    ///
    /// The generation is what makes a slow scan harmless. Every publish compares it, so the newest
    /// request is the only one that can land, however the scans interleave.
    private func beginFolderRequest(_ directory: URL) -> Int {
        folderRequestGeneration += 1
        session.setDirectory(directory)
        let generation = folderRequestGeneration
        watcher.onChange = { [weak self] in
            Task { @MainActor in
                guard let self, self.isCurrentFolderRequest(generation, directory: directory) else { return }
                await self.rescanPreservingCurrent()
            }
        }
        watchSelectedFile(nil)
        // A watcher opens the directory too. Restore saved access and pass
        // preflight in readFolder before opening the descriptor.
        watcher.stop()
        return folderRequestGeneration
    }

    /// Directory events report membership changes, but a write through an existing
    /// descriptor need not touch the directory. Observe just the selected file too.
    private func watchSelectedFile(_ source: ViewerSource?) {
        guard source != watchedFile else { return }
        fileWatcher.stop()
        watchedFile = nil
        guard let source, source.version.exists, session.directory != nil else { return }
        watchedFile = source
        fileWatcher.onChange = watcher.onChange
        fileWatcher.start(watching: source.url)
    }

    /// Recheck on activation in case an editor saved while the descriptor was unavailable.
    func refreshSelectedFileIfNeeded() {
        guard folderRequestsEnabled, let source = watchedFile, !source.isCurrent else { return }
        fileWatcher.onChange?()
    }

    /// Whether the request that started at `generation` is still the session's folder.
    private func isCurrentFolderRequest(_ generation: Int, directory: URL) -> Bool {
        generation == folderRequestGeneration && session.directory == directory
    }

    /// Which folder request the session is waiting for. See `beginFolderRequest`.
    private var folderRequestGeneration = 0

    /// Dimension sorting needs a lazy dimension lookup; every other mode sorts
    /// the metadata already collected during the scan.
    private func sortedItems(_ items: [FolderItem]) async -> [FolderItem] {
        var working = items
        while true {
            let key = session.sortKey, direction = session.sortDirection
            if key == .dimensions { working = await FolderScanner.fillDimensions(working) }
            let sorted = await ImageSort.sortedInBackground(working, by: key, direction: direction)
            if Task.isCancelled || (key == session.sortKey && direction == session.sortDirection) {
                return sorted
            }
        }
    }

    private func rescanPreservingCurrent() async {
        guard folderRequestsEnabled, let directory = session.directory else { return }
        let generation = beginFolderRequest(directory)
        await readFolder(directory, generation: generation, selection: .preserve)
    }

    private func readFolder(_ directory: URL, generation: Int, selection: FolderSelection) async {
        await folderAccessStore.restoreIfNeeded()
        guard isCurrentFolderRequest(generation, directory: directory) else { return }
        if let required = folderAccessStore.directoryRequiringSelection(beforeReading: directory) {
            let failure = FolderReadFailure(directory: directory, awaitingSelectionOf: required)
            folderReadFailure = failure
            failedFolderRequest = (directory, pendingDirectOpenURL.map { .file($0) } ?? selection, generation)
            folderAccessBanner.show(failure)
            refreshEmptyState()
            showFolderPermissionPromptIfNeeded(failure, generation: generation)
            return
        }
        let scope = await folderAccessStore.prepareAccess(to: directory)
        // Keep access alive even if the user removes its saved record during this scan.
        defer { withExtendedLifetime(scope) {} }
        guard isCurrentFolderRequest(generation, directory: directory) else { return }
        watcher.start(watching: directory)
        // Give small folders a chance to publish a complete list in one update.
        // When enumeration is slow, display the requested file independently.
        let preview = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled, let self, self.isCurrentFolderRequest(generation, directory: directory),
                  let file = self.pendingDirectOpenURL, SupportedImageTypes.isCandidate(file),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  self.session.currentItem?.url != file else { return }
            self.session.setItems([FolderItem(url: file)], reason: .navigation)
        }
        defer { preview.cancel() }
        do {
            let items = try await folderScanner.scan(directory: directory,
                                                     excludingExtensions: settings.excludedExtensions,
                                                     includingURL: directlyOpenedFile)
            guard isCurrentFolderRequest(generation, directory: directory) else { return }
            if needsFinderOrder {
                let order = await FinderOrder.read(directory)
                guard isCurrentFolderRequest(generation, directory: directory) else { return }
                if needsFinderOrder {
                    session.finderOrder = order
                    needsFinderOrder = false
                }
            }
            let sorted = await sortedItems(items)
            guard isCurrentFolderRequest(generation, directory: directory) else { return }
            folderAccessStore.noteReadableDirectory(directory)
            clearFolderReadFailure()
            if let file = pendingDirectOpenURL {
                // FolderSession normally falls back to a nearby slot on removal. That is
                // appropriate for navigation, never for an explicit open of a missing file.
                // Scanning the same directory may spell /var as /private/var.
                let target = sorted.firstIndex { $0.displayName == file.lastPathComponent }
                    ?? Self.indexOfAlternateSpelling(file, in: sorted)
                guard let target else {
                    session.setItems([], reason: .navigation)
                    if SupportedImageTypes.isCandidate(file) {
                        let message = "无法打开“\(file.lastPathComponent)”，文件不存在或无法读取。"
                        viewerState.apply(error: message)
                        errorLabel.stringValue = message
                        errorLabel.isHidden = viewerMode != .image
                    }
                    return
                }
                pendingDirectOpenURL = nil
                session.setItems(sorted, preferredIndex: target, reason: .navigation)
            } else if case .first = selection {
                session.setItems(sorted, preferredIndex: 0, reason: .navigation)
                folderBrowser?.reload(.navigation)
            } else {
                switch settings.deleteFollowUp {
                case .smart:
                    session.setItems(sorted, preferredIdentity: session.currentItem?.id
                        ?? directlyOpenedFile.map { FileIdentity(url: $0) })
                case .stayInPlace:
                    session.setItems(sorted, preferredIndex: session.currentIndex)
                }
            }
        } catch {
            guard isCurrentFolderRequest(generation, directory: directory) else { return }
            if case .file(let url) = selection {
                // Reading a selected file and listing its parent have independent permissions.
                session.setItems([FolderItem(url: url)], preferredIdentity: FileIdentity(url: url))
            } else if case .first = selection {
                session.setItems([], reason: .navigation)
                folderBrowser?.reload(.navigation)
            }
            let failure = FolderReadFailure(directory: directory, error: error)
            folderReadFailure = failure
            failedFolderRequest = (directory, pendingDirectOpenURL.map { .file($0) } ?? selection, generation)
            folderAccessBanner.show(failure)
            watcher.stop()
            folderAccessStore.noteReadFailure(failure)
            showFolderPermissionPromptIfNeeded(failure, generation: generation)
        }
    }

    private static func indexOfAlternateSpelling(_ file: URL, in items: [FolderItem]) -> Int? {
        let identity = FolderScanner.identity(for: file)
        guard identity.inode != nil else { return nil }
        return items.firstIndex {
            $0.displayName.caseInsensitiveCompare(file.lastPathComponent) == .orderedSame
                && $0.id.refersToSameFile(as: identity)
        }
    }

    private func clearFolderReadFailure() {
        folderReadFailure = nil
        failedFolderRequest = nil
        permissionPromptShown = false
        folderAccessBanner.show(nil)
    }

    func retryFolderAccess() {
        guard let request = failedFolderRequest,
              isCurrentFolderRequest(request.generation, directory: request.directory) else { return }
        let generation = beginFolderRequest(request.directory)
        failedFolderRequest = (request.directory, request.selection, generation)
        Task { [weak self] in
            await self?.readFolder(request.directory, generation: generation, selection: request.selection)
        }
    }

    private func chooseFolderAccess() {
        guard let failure = folderReadFailure, let request = failedFolderRequest else { return }
        let required = folderAccessStore.directoryRequiringSelection(beforeReading: failure.directory)
        FolderAccessPanel.choose(store: folderAccessStore, for: view.window,
                                 initialDirectory: required ?? failure.directory,
                                 covering: required ?? (failure.isPermission ? failure.directory : nil),
                                 authorizing: required) { [weak self] selected in
            guard let self, self.isCurrentFolderRequest(request.generation, directory: request.directory) else { return }
            // The store notification retries a matching grant. For a missing location, the user
            // can explicitly choose a different directory instead.
            if !FolderAccessStore.covers(selected, request.directory) { self.openFolder(selected) }
        }
    }

    private func showFolderPermissionPromptIfNeeded(_ failure: FolderReadFailure, generation: Int) {
        guard failure.isPermission, settings.promptForFolderAccess, !permissionPromptShown,
              let window = view.window, window.isKeyWindow, window.attachedSheet == nil else { return }
        permissionPromptShown = true
        if folderAccessStore.directoryRequiringSelection(beforeReading: failure.directory) != nil {
            chooseFolderAccess()
            return
        }
        let alert = NSAlert()
        alert.messageText = "需要文件夹访问"
        alert.informativeText = failure.message + "\n选择原文件夹或其上级文件夹后重试。完全磁盘访问由系统单独管理。"
        alert.addButton(withTitle: "选择文件夹…")
        alert.addButton(withTitle: "稍后")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  self.isCurrentFolderRequest(generation, directory: failure.directory) else { return }
            self.chooseFolderAccess()
        }
    }

    @objc private func folderAccessChanged(_ notification: Notification) {
        guard folderRequestsEnabled, let directory = session.directory else { return }
        if let granted = notification.userInfo?["grantedURL"] as? URL {
            if let previous = notification.userInfo?["previousURL"] as? URL,
               FolderAccessStore.covers(previous, directory),
               FolderAccessStore.canonicalPath(previous) != FolderAccessStore.canonicalPath(granted) {
                let suffix = String(FolderAccessStore.canonicalPath(directory)
                    .dropFirst(FolderAccessStore.canonicalPath(previous).count))
                let moved = URL(fileURLWithPath: FolderAccessStore.canonicalPath(granted) + suffix,
                                isDirectory: true)
                if let file = pendingDirectOpenURL ?? session.currentItem?.url {
                    open(url: moved.appendingPathComponent(file.lastPathComponent))
                } else { openFolder(moved) }
            } else if folderReadFailure != nil, FolderAccessStore.covers(granted, directory) {
                retryFolderAccess()
            }
        } else if let removed = notification.userInfo?["removedURL"] as? URL,
                  FolderAccessStore.covers(removed, directory) {
            // Removing a saved record is not proof that ordinary macOS access was revoked.
            Task { [weak self] in await self?.rescanPreservingCurrent() }
        }
    }

    func cancelFolderRequest() {
        guard folderRequestsEnabled else { return }
        folderRequestsEnabled = false
        folderRequestGeneration += 1
        watcher.stop()
        watchSelectedFile(nil)
        sortTask?.cancel()
        failedFolderRequest = nil
        pendingDirectOpenURL = nil
        gallerySelection = nil
        folderBrowser?.teardown()
        folderBrowser?.clearCachedThumbnails(reloadVisible: false)
        session.setItems([])
        loadCurrentImage()
        thumbnailCacheGeneration &+= 1
        thumbnailCache.removeAll()
        thumbnailRetryQueued.removeAll()
        for task in inFlightThumbnails.values { task.cancel() }
        cancelGalleryThumbnails()
        Task { [coordinator, thumbnails] in
            await coordinator.cancelAll()
            await coordinator.purgeCache(keeping: nil)
            await thumbnails.purge()
        }
    }

    public func reloadWithCurrentSort() {
        sortTask?.cancel()
        guard folderRequestsEnabled, !session.items.isEmpty else { return }
        let generation = folderRequestGeneration
        sortTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            // Metadata or removal may republish a newer list while the sort runs.
            // Never restore the previous list, or the selection from before the await.
            while !Task.isCancelled, self.folderRequestGeneration == generation {
                let revision = self.session.itemsRevision
                let sorted = await self.sortedItems(self.session.items)
                guard !Task.isCancelled, self.folderRequestGeneration == generation else { return }
                guard self.session.itemsRevision == revision else { continue }
                self.session.setItems(sorted, preferredIdentity: self.session.currentItem?.id, reason: .sort)
                return
            }
        }
    }

    // MARK: - Decode

    private func loadCurrentImage() {
        decodeRequestGeneration += 1
        pendingPageIndex = nil
        loadState = .empty
        navigatorPreviewTask?.cancel()
        minimap.setPreviewImage(nil)
        stopAnimation()
        clearNativeDetail()
        inFlightLevel = nil
        detailCapability.removeAll()
        resizeUpgradeWorkItem?.cancel()
        resizeUpgradeWorkItem = nil
        displayedLevel = .native
        errorLabel.isHidden = true
        viewerState.errorMessage = nil
        guard let item = session.currentItem, viewerMode == .image else {
            // Grid selection only updates the highlight. A double-click or return to image
            // mode will load the selected source. Never run a full decode for a hidden canvas.
            if session.currentItem == nil { gallerySelection = nil }
            viewerState.applyEmptyState()
            onTitleChanged?(nil)
            refreshTitlebarReadout()
            if viewerMode == .image { renderEmptyState() }
            guard folderRequestsEnabled else { return }
            let generation = decodeRequestGeneration
            Task { [weak self] in
                guard let self, self.decodeRequestGeneration == generation else { return }
                await self.coordinator.cancelAll()
            }
            return
        }

        let index = session.currentIndex ?? 0
        let previous = index > 0 ? session.items[index - 1].url : nil
        let next = index + 1 < session.items.count ? session.items[index + 1].url : nil
        let direction = pendingDirection
        pendingDirection = .unknown

        viewerState.clearForNewImage()
        // The new picture's own fit is allowed again: the flag only protects a zoom made *while this
        // load was in flight*.
        userMovedViewportWhileLoading = false
        onTitleChanged?(item.displayName)
        drawer.setCurrentIndex(index)
        drawer.scrollCurrentIntoView()
        refreshTitlebarReadout()

        startDecode(url: item.url, previous: previous, next: next,
                    direction: direction, target: currentDecodeTarget())
    }

    /// The initial current-image requirement (spec §5.3, frozen by E1):
    /// `required = ceil(max(canvasW, canvasH) × backingScale × 1.5)`, snapped up to a
    /// bucket and capped at 8192. A canvas that has not been laid out yet has no
    /// requirement to state, so it asks for no budget and the decoder bounds the
    /// source at the ceiling instead; a later resize can only ever ask for a coarser
    /// level, never a finer one, which is why the fallback is the safe direction.
    private func currentDecodeTarget() -> DecodeTarget {
        let canvasPoints = canvas.bounds.size
        guard canvasPoints.width > 0, canvasPoints.height > 0 else { return DecodeTarget() }
        let required = DecodeBudget.requiredLongEdge(canvasPoints: canvasPoints,
                                                     backingScale: canvas.backingScale)
        let level = DecodeLevel.bucket(DecodeBudget.bucket(atLeast: required))
        return DecodeTarget(maxPixelSize: DecodeBudget.pixelBudget(for: level))
    }

    /// Starts a decode without touching the state that describes what is on screen:
    /// used both for a fresh load (which clears first) and for a level upgrade after
    /// a resize, where the current bitmap must keep rendering until the replacement
    /// arrives (§9.5: never blank the canvas).
    private func startDecode(url: URL, previous: URL?, next: URL?,
                             direction: NavigationDirection, target: DecodeTarget) {
        decodeRequestGeneration += 1
        let generation = decodeRequestGeneration
        let source = ViewerSource(url)
        if loadState != .displayed(source) { loadState = .loading(source) }
        if let size = session.currentItem?.pixelSize, size.width > 0 {
            inFlightLevel = DecodeBudget.level(
                sourceLongEdge: Int(max(size.width, size.height)), budget: target.maxPixelSize)
        }
        // Re-evaluate the placeholder now: the decode has started, so "no image yet"
        // means "decoding", not "nothing here".
        refreshEmptyState()
        Task { [weak self, coordinator] in
            guard self?.decodeRequestGeneration == generation else { return }
            _ = await coordinator.show(item: url, previous: previous, next: next, direction: direction,
                                       target: target, streamAnimationFrames: false) { [weak self] event in
                Task { @MainActor in
                    guard let self, self.decodeRequestGeneration == generation,
                          self.session.currentItem?.url == url, source.isCurrent else { return }
                    self.handle(event: event, source: source, pageIndex: target.pageIndex)
                }
            }
        }
    }

    /// Whether the tile backend is the right answer for what is on screen right now.
    private func nativeDetailCoversVisibleRegion() -> Bool {
        guard !viewerState.isAnimated, let descriptor = viewerState.descriptor,
              let bitmap = viewerState.currentImage,
              let url = session.currentItem?.url,
              canServeNativeDetail(url) else { return false }
        let sourceSize = descriptor.displayPixelSize
        return NativeTilePlanner.needsNativeDetail(
            sourceLongEdge: Int(max(sourceSize.width, sourceSize.height)),
            proxyLongEdge: max(bitmap.width, bitmap.height),
            physicalScale: viewerState.viewport.zoomScale * canvas.backingScale)
    }

    /// Whether the tile backend can read this source (PNG, 8-bit, not interlaced). Asked
    /// once per file — and per *version* of it: format is a property of the bytes, so a
    /// replacement at the same path must be asked about again.
    private func canServeNativeDetail(_ url: URL) -> Bool {
        let key = "\(url.path)#\(SourceFileIdentity.read(at: url).versionToken)"
        if let known = detailCapability[key] { return known }
        let answer = NativeTileCapability.canServe(url)
        detailCapability[key] = answer
        return answer
    }

    /// A level is "already coming" when the bitmap on screen is at least as sharp, or when
    /// a decode for it is in flight. Both cases must not start another decode: the candidate
    /// would either be redundant or a duplicate of work already running.
    private func isLevelAlreadyComing(_ candidate: DecodeLevel) -> Bool {
        if !ResizeUpgradePolicy.isCoarser(candidate, than: displayedLevel) { return true }
        if let inFlightLevel, !ResizeUpgradePolicy.isCoarser(candidate, than: inFlightLevel) {
            return true
        }
        return false
    }

    // MARK: - Native detail (spec §4.1)

    /// Waits for the gesture to settle before asking for tiles: a pass is a full traversal
    /// of the compressed stream, so it must not start for a viewport that is still moving.
    private func scheduleNativeDetailUpdate() {
        detailWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateNativeDetail() }
        detailWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    /// Recomputes what the viewport needs at native resolution and asks the backend for it.
    private func updateNativeDetail() {
        detailWorkItem = nil
        guard let item = session.currentItem, let descriptor = viewerState.descriptor,
              let bitmap = viewerState.currentImage else {
            // Nothing to show native detail for: stop the pass and drop its tiles and textures
            // rather than only emptying the draw list.
            clearNativeDetail()
            return
        }
        let sourceSize = descriptor.displayPixelSize
        let sourceLongEdge = Int(max(sourceSize.width, sourceSize.height))
        let proxyLongEdge = max(bitmap.width, bitmap.height)
        let physicalScale = viewerState.viewport.zoomScale * canvas.backingScale

        guard !viewerState.isAnimated,
              canServeNativeDetail(item.url),
              NativeTilePlanner.needsNativeDetail(sourceLongEdge: sourceLongEdge,
                                                  proxyLongEdge: proxyLongEdge,
                                                  physicalScale: physicalScale) else {
            // The proxy resolves everything on screen: drop the tiles and their memory
            // rather than keep a cache the viewport cannot use.
            clearNativeDetail()
            return
        }

        let visible = NativeTilePlanner.visibleSourceRect(viewport: viewerState.viewport,
                                                          sourcePixelSize: sourceSize,
                                                          viewSize: canvas.bounds.size)
        // Warm plan instead of a one-tile ring: one viewport in each direction, clamped by the
        // CPU tile budget. The sweep (results/warm-strategy-sweep.txt) is what sets the budget —
        // measured, the full nine-grid is 3.38 GiB at physicalScale 0.2 and 150 MiB at 1.0.
        // Where the viewport is travelling, in source space: the tiles on that side are the ones
        // about to enter, so they are ordered first. Derived from the visible rectangle itself, so
        // there is no view-to-source sign ambiguity to get wrong.
        let hint = WarmAreaPolicy.directionHint(from: lastDetailVisibleRect, to: visible)
        lastDetailVisibleRect = visible
        lastDetailDirectionHint = hint
        guard let warmPlan = WarmAreaPolicy.plan(visible: visible, sourcePixelSize: sourceSize,
                                                 tileSize: nativeDetailTileSize,
                                                 cpuBudgetBytes: nativeDetailCPUBudgetBytes,
                                                 margin: WarmAreaPolicy.requestedMargin,
                                                 directionHint: hint) else {
            // The geometry is unusable for a plan, which is a reason to disable native detail, not
            // just to publish nothing: the previous plan and its pass would otherwise keep running.
            warmPlanNilCleanups += 1
            clearNativeDetail()
            return
        }
        nativeDetailClampedByBudget = warmPlan.clampedByBudget
        // Tiles are minified at the low end of the native-detail range (measured threshold ≈ 0.2),
        // where the D-series mipmap argument applies; magnified tiles skip the chain, which also
        // keeps their upload out of the main thread's way.
        canvas.setTileMipmapsEnabled(physicalScale < 1.0)
        let plan = warmPlan.plan
        setDetailPlan(plan, source: item.url)
        // Keep what is resident for the *new* plan: publishing empty with an empty resident set here
        // trimmed every texture on each plan update, so a pan re-uploaded tiles that were already on
        // the GPU (measured: 18 uploads for a half-viewport pan whose tiles were all warm).
        publishNativeTiles([], residentKeys: residentKeysForTesting(plan: plan, source: item.url))
        warmTileCount = 0
        let url = item.url
        // Everything a request needs is captured here, while the plan is created, on the main actor:
        // the generation it belongs to and the source metadata it must be decoded with. Reading any
        // of it inside the task would let a request for one source run with another source's
        // orientation or colour space, and let an abandoned plan read the *current* generation and
        // pass the publication guard as if it were current.
        let generation = detailPublicationGeneration
        let colorSpace = bitmap.colorSpace
        let orientation = SourceOrientation(descriptor.orientation)
        detailLifecycleEpoch &+= 1
        let lifecycleEpoch = detailLifecycleEpoch
        Task { [weak self] in
            guard let self else { return }
            if let hook = self.directRequestPauseHook { await hook() }
            guard generation == self.detailPublicationGeneration else {
                self.staleDirectRequestSkips += 1
                return
            }
            self.recordRequestSnapshotForTesting(url, colorSpace, orientation)
            await self.nativeDetail.request(plan: plan, source: url,
                                            colorSpace: colorSpace,
                                            orientation: orientation,
                                            epoch: lifecycleEpoch)
            guard generation == self.detailPublicationGeneration else {
                self.staleDirectPublicationDiscards += 1
                return
            }
            await self.publishCachedTiles(for: plan, source: url, generation: generation)
        }
    }

    /// Publishes what the viewport can use right now — cached visible tiles, so a pan back to a
    /// visited region is sharp immediately — and hands the rest of the plan to the renderer's
    /// background uploader.
    private func publishCachedTiles(for plan: NativeTilePlan, source: URL,
                                    generation: UInt64) async {
        await refreshPublishedSets(for: plan, source: source, generation: generation)
    }

    /// The three sets, explicitly: visible (drawn), warm (resident, not drawn), and the union the
    /// renderer trims its texture cache against. Keeping them separate is the whole point — the
    /// previous version published visible+warm as the draw list *and* computed the warm set as the
    /// difference against that same list, which made it empty and left the background uploader
    /// with nothing to do.
    private func refreshPublishedSets(for plan: NativeTilePlan, source: URL,
                                      generation: UInt64) async {
        let started = Date()
        let visible = await nativeDetail.cachedVisibleTiles(for: plan, source: source)
        let warm = await nativeDetail.cachedWarmTiles(for: plan, source: source)
        let residentKeys = await nativeDetail.residentKeys(for: plan, source: source)
        if let hook = publicationPauseHook { await hook() }
        await MainActor.run {
            // The plan may have changed while this publication was reading the scheduler. Applying
            // now would put the previous plan's tiles back on the canvas and hand the renderer the
            // previous resident set, bypassing the renderer's own stale-plan guard from above.
            guard generation == self.detailPublicationGeneration else {
                self.publicationStats.stalePublicationDiscarded += 1
                return
            }
            self.publicationStats.publicationRuns += 1
            self.publicationStats.generation = Int(self.detailPublicationGeneration)
            self.publicationStats.visibleTilesMaterialized += visible.count
            self.publicationStats.warmTilesMaterialized += warm.count
            let mainStarted = Date()
            self.publishNativeTiles(visible, residentKeys: residentKeys)
            // Only the tiles that became warm since the last publication: re-offering the whole warm
            // set every time is what made the pass quadratic, and the uploader is the only consumer.
            let newWarm = warm.filter { !self.submittedWarmKeys.contains($0.key) }
            if !newWarm.isEmpty {
                self.canvas.warmTileTextures(newWarm)
                self.publicationStats.warmSubmissionCount += newWarm.count
            }
            self.submittedWarmKeys = Set(warm.map { $0.key })
            self.warmTileCount = warm.count
            self.publicationStats.mainThreadPublicationMS +=
                Date().timeIntervalSince(mainStarted) * 1000
            self.publicationStats.publicationDurationMS +=
                Date().timeIntervalSince(started) * 1000
        }
    }

    private func publishNativeTiles(_ tiles: [NativeTile], residentKeys: Set<NativeTileKey>) {
        publishedResidentKeys = residentKeys
        if tiles.isEmpty { submittedWarmKeys = [] }
        canvas.nativeTiles = tiles
        // Trim against what is *resident*, not against what is drawn: trimming to the draw set
        // deleted the warm textures the background uploader had just created.
        canvas.trimTileTextures(keeping: residentKeys)
        nativeDetailTileCount = tiles.count
    }

    /// Hands the warm (not yet visible) tiles to the renderer's background uploader, so a pan onto
    /// them is a draw rather than an upload. Bounded by the GPU budget the renderer was given.
    /// Tiles currently drawn, for the acceptance runner and the tests.
    private(set) var nativeDetailTileCount = 0

    /// Turns native detail off, completely. Every path that disables it goes through here: the
    /// previous version had four hand-written variants, and two of them — the missing current item
    /// and an unusable warm plan — cleared only the draw list, leaving the scheduler's pass running
    /// and its textures resident for an image nobody was looking at any more.
    private func clearNativeDetail() {
        detailWorkItem?.cancel()
        detailWorkItem = nil
        setDetailPlan(nil, source: nil)
        publishNativeTiles([], residentKeys: [])
        warmTileCount = 0
        submittedWarmKeys.removeAll()
        lastDetailVisibleRect = nil
        lastDetailDirectionHint = .zero
        nativeDetailClampedByBudget = false
        // The clear takes the next lifecycle epoch, so a purge that arrives after a later request is
        // ignored instead of wiping the pass that replaced this one.
        detailLifecycleEpoch &+= 1
        let epoch = detailLifecycleEpoch
        Task { [nativeDetail] in await nativeDetail.stopAndPurge(epoch: epoch) }
    }

    /// Runs the real detail update for the current viewport, without going through the image load
    /// (which clears unconditionally and would hide which branch was taken).
    func updateNativeDetailForTesting() { updateNativeDetail() }

    /// Re-runs the image load with whatever the session currently holds — the way deleting the last
    /// item in a folder does. Nothing else about the viewer changes.
    func reloadCurrentImageForTesting() { loadCurrentImage() }

    /// The current item's URL, for tests that switch sources.
    var currentItemURLForTesting: URL? { session.currentItem?.url }

    /// The renderer's resident set, for tests that assert a stale publication did not rewrite it.
    var residentKeysForTesting: Set<NativeTileKey> {
        canvas.metalRendererForTesting?.residentKeySnapshot() ?? []
    }

    /// The resident set the viewer last published, which is what it hands the renderer. Unlike the
    /// renderer's own set this is not subject to live eviction, so a test can compare it exactly.
    var publishedResidentKeysForTesting: Set<NativeTileKey> { publishedResidentKeys }

    /// Pans by a number of viewports, the way a drag does: the same input the acceptance harness
    /// uses to move the viewport without touching the zoom.
    func panForTesting(byViewports viewports: Double) {
        var viewport = canvasViewportForTesting
        let visibleWidth = viewport.zoomScale > 0 ? canvas.bounds.width / viewport.zoomScale : 0
        let sourceWidth = viewerState.descriptor?.displayPixelSize.width ?? 8448
        guard sourceWidth > 0 else { return }
        viewport.normalizedCenter = CGPoint(
            x: viewport.normalizedCenter.x + (visibleWidth * viewports / sourceWidth),
            y: viewport.normalizedCenter.y)
        canvasViewportForTesting = viewport
    }

    /// The tiles the canvas is holding, for tests that need to inspect their pixels.
    var canvasNativeTilesForTesting: [NativeTile] { canvas.nativeTiles }

    /// The canvas itself, for measurements that map view points to source pixels.
    var canvasViewForTesting: ImageCanvasView { canvas }

    /// Measured budget for decoded tiles (results/warm-strategy-sweep.txt): at 0.5 the full
    /// nine-grid is 580 MiB and at 0.2 it is 3.38 GiB, so 256 MiB keeps the nine-grid at 1.0 and
    /// 2.0 while clamping it at 0.5 and 0.2 — where the viewport itself is already hundreds of
    /// megabytes and visible tiles win unconditionally.
    /// The warm-area budget *is* the cache's budget — one number, not two. A policy planning for
    /// 256 MiB while the cache evicted at 192 MiB promised residency it could not deliver.
    var nativeDetailCPUBudgetBytes: Int { nativeDetail.cacheCostLimit }

    /// Set when the last warm plan was clamped by the budget, for tests and the acceptance runner.
    private(set) var nativeDetailClampedByBudget = false

    /// The plan's keys, synchronously: the cache is lock-protected, so the trim target can be
    /// computed without awaiting the scheduler.
    func residentKeysForTesting(plan: NativeTilePlan, source: URL) -> Set<NativeTileKey> {
        Set(plan.allCoordinates.map {
            NativeTileKey(sourcePath: source.path, tileSize: plan.tileSize, x: $0.x, y: $0.y)
        })
    }

    /// The visible source rectangle the last plan was built from, for the direction hint.
    private var lastDetailVisibleRect: CGRect?

    /// The last plan and the hint it was ordered with, for tests.
    var detailPlanForTesting: (plan: NativeTilePlan, hint: CGVector)? {
        guard let detailPlan else { return nil }
        return (detailPlan, lastDetailDirectionHint)
    }

    private(set) var lastDetailDirectionHint: CGVector = .zero

    /// Tiles resident in the backend's cache, synchronously readable for instrumentation.
    /// Real counts for tests and the acceptance runner. The previous version reported the
    /// *published* tile count as the cache count, which hid the difference between drawn and
    /// resident tiles exactly when it mattered.
    struct NativeDetailDiagnostics: Equatable {
        var visibleTiles = 0
        var warmTiles = 0
        var cpuCacheTiles = 0
        var cpuCacheBytes = 0
        var cpuPinnedTiles = 0
        var cpuBudgetBytes = 0
        var gpuResidentTiles = 0
        var gpuWarmTiles = 0
        var gpuTextureBytes = 0
        var gpuBudgetBytes = 0
        /// Total tile uploads, both callers.
        var gpuUploads = 0
        /// Hits on the draw path. Background warm hits are counted separately: mixing them made a
        /// pan look like it had more foreground hits than it did.
        var gpuCacheHits = 0
        var gpuBackgroundHits = 0
        var gpuBackgroundUploads = 0
        /// Uploads on the draw path — the ones the user could wait for.
        var gpuSynchronousUploads = 0
        var gpuInFlight = 0
        var gpuStaleDiscarded = 0
        /// Uploads thrown away because their tile left the plan, and queue entries dropped before
        /// they became textures.
        var gpuStalePlanDiscarded = 0
        var gpuStalePlanSkipped = 0
        /// Textures physically created, entries inserted, and creations dropped as duplicates.
        var gpuPhysicalCreations = 0
        var gpuResidentInsertions = 0
        var gpuDuplicateDiscarded = 0
        var gpuDuplicateWarmSkips = 0
        /// Textures created, counted at creation: the dedup metric that cannot be hidden by a
        /// discarded duplicate.
        var gpuTextureCreations = 0
        var gpuProtectedTiles = 0
        /// Invariant: the GPU LRU mentions each resident entry exactly once.
        var gpuLruConsistent = true
        var clampedByBudget = false
    }

    private(set) var warmTileCount = 0

    /// What one publication costs. The counters exist because "one publication per decoded tile"
    /// makes the pass quadratic: every arrival walks the whole warm set again, and every arrival
    /// retains a fresh copy of the tile arrays while it waits for the main thread.
    struct PublicationDiagnostics: Equatable {
        var tileArrivals = 0
        var publicationRequests = 0
        var publicationRuns = 0
        var publicationCoalesced = 0
        var visibleTilesMaterialized = 0
        var warmTilesMaterialized = 0
        var warmSubmissionCount = 0
        var pendingPublications = 0
        var maxPendingPublications = 0
        public var publicationDurationMS = 0.0
        public var mainThreadPublicationMS = 0.0
        /// Publications dropped because the plan changed while they were reading the scheduler.
        public var stalePublicationDiscarded = 0
        public var generation = 0
    }

    private(set) var publicationStats = PublicationDiagnostics()
    /// Warm tiles already handed to the uploader, so the next publication submits only the delta.
    private var submittedWarmKeys: Set<NativeTileKey> = []
    private var publicationScheduled = false
    private var publicationDirty = false
    private var publishedResidentKeys: Set<NativeTileKey> = []
    /// Bumped whenever the plan, its source, or the bitmap changes. A publication that started under
    /// an older generation may not apply its result: it would put the previous plan's tiles back on
    /// screen and hand the renderer the previous resident set, bypassing the renderer's own
    /// stale-plan guard from above.
    private var detailPublicationGeneration: UInt64 = 0
    /// Numbers every native-detail operation so the scheduler can tell a late cleanup from the
    /// request that replaced it.
    private var detailLifecycleEpoch: UInt64 = 0
    /// Diagnostics: how many times the unusable-warm-plan branch disabled native detail. The test
    /// that claimed to cover it went through `loadCurrentImage`, which clears unconditionally, so it
    /// never reached this branch.
    private(set) var warmPlanNilCleanups = 0

    /// Test-only: awaited inside a publication between the scheduler reads and the apply, so a test
    /// can change the plan while a publication is in flight without depending on real timing.
    var publicationPauseHook: (() async -> Void)?

    /// Test-only: awaited at the top of the direct request task, before it reads any metadata or
    /// calls the scheduler, so a test can change the source while the request is still pending.
    var directRequestPauseHook: (() async -> Void)?

    /// Test-only: what the last direct request put on the wire — the source it asked for and the
    /// metadata it sent with it. A request whose source and metadata come from different snapshots
    /// shows up here.
    var requestSnapshotsForTesting: [(source: URL, colorSpace: CGColorSpace?,
                                     orientation: SourceOrientation)] = []

    func recordRequestSnapshotForTesting(_ source: URL, _ colorSpace: CGColorSpace?,
                                         _ orientation: SourceOrientation) {
        requestSnapshotsForTesting.append((source, colorSpace, orientation))
    }

    /// Test-only counters, so a test can tell "the request never started" apart from "the request ran
    /// and its publication was dropped".
    private(set) var staleDirectRequestSkips = 0
    private(set) var staleDirectPublicationDiscards = 0

    /// The plan and its source are set together, and every change invalidates publications that are
    /// still reading the scheduler.
    private func setDetailPlan(_ plan: NativeTilePlan?, source: URL?) {
        detailPlan = plan
        detailSource = source
        detailPublicationGeneration &+= 1
    }

    /// How long arrivals are collected before one publication runs. Zero means one run-loop turn:
    /// the progressive display must not be delayed by a debounce.
    var publicationCoalescingInterval: TimeInterval = 0

    /// Measurement switch: with coalescing off, every arrival publishes on its own, which is the
    /// behaviour the coalescing exists to replace. The benchmark turns it off to measure both paths
    /// on one binary.
    var publicationCoalescingEnabled = true

    func publicationDiagnostics() -> PublicationDiagnostics { publicationStats }

    func resetPublicationDiagnostics() {
        publicationStats = PublicationDiagnostics()
    }

    /// Tiles in the backend's CPU cache, as opposed to tiles currently drawn.
    var nativeDetailCacheCountForTesting: Int { nativeDetail.cache.count }

    func nativeDetailDiagnostics() -> NativeDetailDiagnostics {
        var report = NativeDetailDiagnostics()
        report.visibleTiles = nativeDetailTileCount
        report.warmTiles = warmTileCount
        // The cache is a lock-protected class, so its occupancy is readable without awaiting the
        // scheduler — which matters for diagnostics that must not suspend.
        report.cpuCacheTiles = nativeDetail.cache.count
        report.cpuCacheBytes = nativeDetail.cache.byteCount
        report.cpuPinnedTiles = nativeDetail.cache.pinnedKeys.count
        report.cpuBudgetBytes = nativeDetail.cacheCostLimit
        let gpu = canvas.tileTextureDiagnostics()
        report.gpuResidentTiles = gpu.resident
        report.gpuWarmTiles = max(0, gpu.resident - nativeDetailTileCount)
        report.gpuTextureBytes = gpu.bytes
        report.gpuBudgetBytes = gpu.budget
        report.gpuUploads = gpu.foregroundUploads + gpu.backgroundUploads
        report.gpuCacheHits = gpu.foregroundHits
        report.gpuBackgroundHits = gpu.backgroundHits
        report.gpuBackgroundUploads = gpu.backgroundUploads
        report.gpuSynchronousUploads = gpu.foregroundUploads
        report.gpuInFlight = gpu.inFlight
        report.gpuStaleDiscarded = gpu.staleVariantDiscarded
        report.gpuStalePlanDiscarded = gpu.stalePlanDiscarded
        report.gpuStalePlanSkipped = gpu.stalePlanSkipped
        report.gpuPhysicalCreations = gpu.textureCreations
        report.gpuResidentInsertions = gpu.residentInsertions
        report.gpuDuplicateDiscarded = gpu.duplicateDiscarded
        report.gpuDuplicateWarmSkips = gpu.duplicateWarmSkips
        report.gpuTextureCreations = gpu.textureCreations
        report.gpuProtectedTiles = gpu.protectedTiles
        report.gpuLruConsistent = gpu.lruIsConsistent
        report.clampedByBudget = nativeDetailClampedByBudget
        return report
    }

    private var nativeDetailTileSize: Int { 512 }

    // MARK: - Level upgrades (spec §9.5)

    /// Debounced: a resize or a zoom that crosses a bucket boundary costs a full
    /// bounded decode, so it only starts once the gesture has settled, only when
    /// nobody is dragging, and only when the bitmap on screen is undersampled for
    /// the current geometry *and* zoom.
    private func scheduleLevelUpgrade() {
        resizeUpgradeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.upgradeLevelForCurrentGeometry() }
        resizeUpgradeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ResizeUpgradePolicy.debounce, execute: work)
    }

    private func upgradeLevelForCurrentGeometry() {
        resizeUpgradeWorkItem = nil
        guard pendingPageIndex == nil, viewerMode == .image, folderRequestsEnabled,
              let item = session.currentItem, let descriptor = viewerState.descriptor,
              loadState == .displayed(ViewerSource(item.url)) else { return }
        // Still moving: wait for the geometry to settle instead of starting a decode
        // the next resize would invalidate.
        guard !canvas.isInteracting else {
            scheduleLevelUpgrade()
            return
        }
        // Animation frames are decoded outside the budget, so a level upgrade would
        // only fight the frame clock.
        guard !viewerState.isAnimated else { return }

        let level = ResizeUpgradePolicy.level(
            current: displayedLevel,
            sourcePixelSize: descriptor.pixelSize,
            canvasPoints: canvas.bounds.size,
            backingScale: canvas.backingScale,
            zoomScale: viewerState.viewport.zoomScale,
            quarterTurns: viewerState.viewport.normalizedQuarterTurns,
            isInteracting: false
        )
        guard let level else { return }
        // When the native-detail backend is serving this viewport, a coarser whole-image
        // level would be a second full traversal of the same stream for pixels the tiles
        // already deliver at higher quality. The proxy stays as the base layer and the
        // tiles sharpen the visible region; the level path resumes as soon as the view no
        // longer needs native detail (zoom out, or an unsupported format).
        if nativeDetailCoversVisibleRegion() { return }
        guard !isLevelAlreadyComing(level) else { return }
        inFlightLevel = level
        let index = session.currentIndex ?? 0
        startDecode(url: item.url,
                    previous: index > 0 ? session.items[index - 1].url : nil,
                    next: index + 1 < session.items.count ? session.items[index + 1].url : nil,
                    direction: .unknown,
                    target: DecodeTarget(maxPixelSize: DecodeBudget.pixelBudget(for: level),
                                         pageIndex: viewerState.pageIndex))
    }

    private func handle(event: DecodeEvent, source: ViewerSource, pageIndex: Int) {
        pendingPageIndex = nil
        inFlightLevel = nil
        switch event {
        case let .head(head):
            let isNewPicture = loadState != .displayed(source)
            loadState = .displayed(source)
            displayedLevel = head.level
            viewerState.apply(head: head, startsFitted: isNewPicture, pageIndex: pageIndex)
            errorLabel.isHidden = true
            // The drawer asks for its thumbnails as soon as its cells exist, which is usually before
            // the first bitmap arrives. For an oversized file the current item has no bitmap yet at
            // that moment, so the request is answered by the oversized policy with a placeholder —
            // and nothing asks again. Measured on the investigation image: exactly one request in the
            // whole session (requests=1 after 34 s) and a permanent placeholder in the row.
            retryCurrentItemThumbnail()
            onDescriptorAvailable?(head.descriptor)
            // Once per displayed image, as the navigator's own documentation states.
            regenerateNavigatorPreview()
            if head.descriptor.animated {
                startAnimation(descriptor: head.descriptor, autoplay: settings.autoplayAnimations)
            }
        case let .frame(frame):
            // Streamed frames are animation frames. A multi-page document keeps its
            // first page until the user navigates.
            if viewerState.isAnimated {
                viewerState.apply(frame: frame)
            }
        case let .failure(message):
            if loadState == .displayed(source), viewerState.currentImage != nil {
                // Keep the last good page or proxy when a refinement fails.
                presentTransientError(message)
                return
            }
            loadState = .failed(source)
            viewerState.apply(error: message)
            errorLabel.stringValue = message
            errorLabel.isHidden = message.isEmpty
            refreshEmptyState()
        }
    }

    private func renderEmptyState() {
        canvas.renderImage = nil
        refreshEmptyState()
    }

    /// Shows the welcome/empty UI only when there is genuinely nothing to show:
    /// no decoded image and no error to explain why. A decode in flight is its own
    /// state — an oversized source takes ~16 s, and "this folder has no supported
    /// images" is a different, wrong claim during that window (spec §12). When the
    /// previous image is still on screen there is nothing to explain: it stays until
    /// the replacement is ready.
    private func refreshEmptyState() {
        let hasImage = viewerState.currentImage != nil
        let hasError = !(viewerState.errorMessage ?? "").isEmpty
        guard !hasImage, !hasError else {
            setEmptyState(visible: false)
            return
        }
        let awaitingFile = pendingDirectOpenURL.map(SupportedImageTypes.isCandidate) == true && folderReadFailure == nil
        if loadState.isLoading || awaitingFile {
            guard canvas.renderImage == nil else {
                setEmptyState(visible: false)
                return
            }
            emptyState.apply(reason: .loading)
            setEmptyState(visible: true)
            return
        }
        emptyState.apply(reason: session.directory == nil ? .noImageOpened : .folderHasNoImages)
        setEmptyState(visible: true)
    }

    /// Called by the backend when a tile is decoded.
    ///
    /// One publication per arrival is quadratic: a publication walks the whole warm set, so a pass
    /// of N tiles does about N²/2 tile visits. Arrivals that land while a publication is already
    /// scheduled are absorbed by it, and the state is re-read after it completes, so the display is
    /// still progressive — the first tiles appear while the pass is running, not after it.
    func nativeTileArrived() {
        guard detailPlan != nil, detailSource != nil else { return }
        publicationStats.tileArrivals += 1
        publicationDirty = true
        schedulePublication()
    }

    private func schedulePublication() {
        guard publicationCoalescingEnabled else {
            publicationStats.publicationRequests += 1
            publicationStats.pendingPublications += 1
            publicationStats.maxPendingPublications = max(publicationStats.maxPendingPublications,
                                                         publicationStats.pendingPublications)
            publicationStats.pendingPublications -= 1
            runScheduledPublication()
            return
        }
        guard !publicationScheduled else {
            publicationStats.publicationCoalesced += 1
            return
        }
        publicationScheduled = true
        publicationStats.publicationRequests += 1
        publicationStats.pendingPublications += 1
        publicationStats.maxPendingPublications = max(publicationStats.maxPendingPublications,
                                                     publicationStats.pendingPublications)
        let interval = publicationCoalescingInterval
        let run: @MainActor @Sendable () -> Void = { [weak self] in self?.runScheduledPublication() }
        if interval > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: run)
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    private func runScheduledPublication() {
        guard let plan = detailPlan, let url = detailSource else {
            finishPublication()
            return
        }
        publicationDirty = false
        let generation = detailPublicationGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.refreshPublishedSets(for: plan, source: url, generation: generation)
            self.finishPublication()
        }
    }

    private func finishPublication() {
        guard publicationCoalescingEnabled else { return }
        publicationScheduled = false
        publicationStats.pendingPublications = max(0, publicationStats.pendingPublications - 1)
        // Arrivals that landed while this publication ran are published now, in one more pass.
        if publicationDirty { schedulePublication() }
    }

    private func setEmptyState(visible: Bool) {
        let visible = visible && viewerMode == .image
        emptyState.isHidden = !visible
        emptyState.alphaValue = visible ? 1 : 0
    }

    private func refreshCanvas() {
        let wantsFit = viewerState.consumeFitRequest()
        if wantsFit && (canvas.viewport.normalizedQuarterTurns != 0 || canvas.viewport.mirroredHorizontally) {
            var viewport = canvas.viewport
            viewport.viewRotationQuarterTurns = 0
            viewport.mirroredHorizontally = false
            canvas.viewport = viewport
        }
        // Publish pixels and geometry together: the bitmap may be a bounded proxy,
        // so the descriptor is what tells the canvas how large the source is.
        if let bitmap = viewerState.currentImage, let descriptor = viewerState.descriptor {
            canvas.renderImage = RenderImage(bitmap: bitmap, descriptor: descriptor)
        } else {
            canvas.renderImage = nil
        }
        canvas.refit()
        // A picture the user did not choose a zoom for starts fitted. The request comes from the
        // state (only a new image raises it), so a re-decode of the same picture at another level
        // leaves the zoom alone — and so does a zoom the user asked for while this picture was
        // still decoding, which is the case that made pinch-to-zoom look broken after opening a
        // large file from the folder browser: the gesture worked, and then the arrival of the
        // picture reset it seconds later.
        let keepUserZoom = userMovedViewportWhileLoading
        userMovedViewportWhileLoading = false
        let appliesFit = viewerState.currentImage == nil || (wantsFit && !keepUserZoom)
        GestureTrace.note("refreshCanvas wantsFit=\(wantsFit) keepUserZoom=\(keepUserZoom) "
                          + "appliesFit=\(appliesFit) zoom=\(canvas.viewport.zoomScale) "
                          + "fit=\(canvas.viewport.fitScale)")
        if appliesFit {
            canvas.setZoomToFit()
            GestureTrace.note("refreshCanvas fitted -> \(canvas.viewport.zoomScale)")
        }
        viewerState.viewport = canvas.viewport
        refreshEmptyState()
        // Fixed chrome (dock, bottom bar) follows the presence of an image, so it
        // must be re-evaluated when the image changes rather than only on the next
        // pointer event.
        applyChromeVisibility()
        // `regenerateNavigatorPreview()` is deliberately NOT called here: this runs for
        // every animation frame, and rebuilding a navigator preview (plus its layout
        // pass) per frame starved the display cycle — measured, only 54 of 81 published
        // frames were ever drawn. It runs when the image changes instead, which is what
        // its own documentation already promised.
        refreshMinimap()
        refreshTitlebarReadout()
    }

    // MARK: - Animation

    private func startAnimation(descriptor: ImageDescriptor, autoplay: Bool) {
        stopAnimation()
        let plays: Int
        switch settings.animationLoop {
        case .followSource: plays = descriptor.loopCount ?? 1
        case .once: plays = 1
        case .infinite: plays = 0
        }
        let durations = descriptor.frameDurations.map { $0.isFinite && $0 > 0 ? $0 : 0.1 }
        guard let timeline = try? AnimationTimeline(durations: durations, loops: max(0, plays)) else { return }
        animationTimeline = timeline
        let buffer = AnimationFrameBuffer(url: descriptor.sourceURL, descriptor: descriptor,
                                          device: canvas.animationDevice, totalPlays: max(0, plays))
        animationBuffer = buffer; buffer.start()
        viewerState.playback = autoplay ? .playing : .paused
        startAnimationTimer()
        refreshPlaybackChrome()
    }

    private func stopAnimationRefresh() {
        animationTimer?.invalidate(); animationTimer = nil
        animationDisplayLink?.invalidate(); animationDisplayLink = nil
    }

    private func stopAnimation() {
        stopAnimationRefresh()
        animationBuffer?.stop(); animationBuffer = nil
        canvas.animationFrame = nil
        animationTimeline = nil; animationClock = AnimationMediaClock()
        animationLastSequence = -1; animationClockStarted = false; animationCompleted = false
    }

    private func startAnimationTimer() {
        stopAnimationRefresh()
        if canvas.window != nil {
            animationRefreshTarget.tick = { [weak self] link in self?.animationTick(presentationTime: link.targetTimestamp) }
            let link = canvas.displayLink(target: animationRefreshTarget, selector: #selector(AnimationRefreshTarget.fire))
            let maximum = Float(canvas.window?.screen?.maximumFramesPerSecond ?? 60)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: maximum, maximum: maximum, preferred: maximum)
            link.add(to: .main, forMode: .common)
            animationDisplayLink = link
        } else {
            // Tests / a viewer not yet attached to a screen still advance correctly.
            let timer = Timer(timeInterval: 1.0 / 240.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.animationTick() }
            }
            RunLoop.main.add(timer, forMode: .common); animationTimer = timer
        }
    }

    private func synchronizeAnimationPlayback() {
        let now = ProcessInfo.processInfo.systemUptime
        if viewerState.playback == .playing {
            if animationCompleted, let descriptor = viewerState.descriptor {
                startAnimation(descriptor: descriptor, autoplay: true)
                return
            }
            animationClock.resume(at: now)
            animationBuffer?.updateClock(elapsed: animationClock.elapsed(at: now), running: true)
            if animationTimeline != nil, animationTimer == nil, animationDisplayLink == nil { startAnimationTimer() }
        } else {
            animationClock.pause(at: now)
            animationBuffer?.updateClock(elapsed: animationClock.elapsed(at: now), running: false)
            canvas.discardAnimationPresentationInterval()
            if animationClockStarted { stopAnimationRefresh() }
        }
    }

    private func animationTick(presentationTime: Double? = nil) {
        guard let buffer = animationBuffer, let timeline = animationTimeline else { return }
        if let error = buffer.diagnostics.error {
            stopAnimationRefresh()
            viewerState.pausePlayback()
            viewerState.errorMessage = error
            errorLabel.stringValue = error; errorLabel.isHidden = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        // A display-link callback arrives before its intended refresh. Select the
        // source frame for that refresh, rather than callback-arrival jitter.
        let renderTime = presentationTime.map { $0.isFinite && $0 > now ? $0 : now } ?? now
        guard animationClockStarted || buffer.isPrimed else { return }
        // The clock begins only once frame zero is ready. Thereafter missing frames
        // never shift the epoch; only an explicit user pause changes elapsed time.
        let elapsed = animationClockStarted ? animationClock.elapsed(at: renderTime) : 0
        let producerElapsed = animationClockStarted ? animationClock.elapsed(at: now) : nil
        let position = timeline.position(at: elapsed)
        if position.sequence != animationLastSequence,
           let frame = buffer.frame(sequence: position.sequence, elapsed: producerElapsed,
                                    minimumSequence: animationLastSequence + 1) {
            if !animationClockStarted {
                animationClock.start(at: renderTime); animationClockStarted = true
                if viewerState.playback != .playing { animationClock.pause(at: now) }
                buffer.updateClock(elapsed: 0, running: viewerState.playback == .playing)
            }
            if frame.texture != nil { canvas.animationFrame = frame; viewerState.frameIndex = frame.index }
            else if let image = frame.bitmap {
                // Keep the lease until this bitmap leaves the view, including redraws.
                canvas.animationFrame = frame
                viewerState.apply(frame: DecodedFrame(image: image, index: frame.index, duration: nil))
            }
            animationLastSequence = frame.sequence
            canvas.recordAnimationPoll(sequence: position.sequence, at: now, available: frame.sequence == position.sequence)
            if viewerState.playback != .playing { stopAnimationRefresh() }
        } else if animationClockStarted {
            canvas.recordAnimationPoll(sequence: position.sequence, at: now, available: position.sequence == animationLastSequence)
            // A second frame lookup could consume and immediately discard a frame
            // that became ready between the two calls. Update only the clock here.
            buffer.updateClock(elapsed: producerElapsed ?? 0, running: viewerState.playback == .playing)
        }
        if position.finished, animationLastSequence == position.sequence {
            animationCompleted = true
            viewerState.pausePlayback(); stopAnimationRefresh()
            buffer.stop() // the displayed lease survives; unused frames are released
        }
    }

    private func refreshPlaybackChrome() {
        toolDock.setAnimated(viewerState.isAnimated, isPlaying: viewerState.playback == .playing)
        refreshInfoCard()
    }

    // MARK: - Drawer

    private func rebuildDrawer() {
        // A drawer rebuild never touches the canvas frame or zoom: it only
        // overlays an existing region, and rows are virtualized.
        drawer.thumbnailProvider = { [weak self] item in self?.thumbnailCache[item.url]?.image }
        drawer.onThumbnailNeeded = { [weak self] index, item in
            self?.requestThumbnail(at: index, for: item)
        }
        drawer.rebuild(items: session.items, currentIndex: session.currentIndex)
    }

    /// Re-requests the current item's thumbnail once its bitmap exists. The cell already exists and
    /// is not rebuilt, so without this the row keeps the placeholder although the source it needs is
    /// now in memory.
    /// Test entry point: what the drawer asks for when a row needs its thumbnail.
    func requestThumbnailForTesting(_ item: FolderItem) {
        guard let index = session.items.firstIndex(where: { $0.url == item.url }) else { return }
        requestThumbnail(at: index, for: item)
    }

    /// How many thumbnail requests have been started for one URL, for tests that assert a retry did
    /// not duplicate work while other URLs were legitimately in flight.
    func thumbnailRequestsForTesting(_ url: URL) -> Int { thumbnailRequestsPerURL[url] ?? 0 }

    func retryCurrentItemThumbnail() {
        // Never clears the in-flight flag: a request that is still running is exactly the case this
        // retry must not duplicate, and `requestThumbnail` queues the retry behind it instead.
        guard let item = session.currentItem, let index = session.currentIndex,
              thumbnailCache[item.url] == nil, viewerState.currentImage != nil else { return }
        requestThumbnail(at: index, for: item)
    }

    /// Thumbnail cache size, counted the way the images are actually stored (w × h × 4). There is no
    /// budget on it: this is the number that would justify one.
    var thumbnailCacheCountForTesting: Int { thumbnailCache.count }

    var thumbnailCacheBytesForTesting: Int {
        thumbnailCache.values.reduce(0) { $0 + Self.byteCost(of: $1.image) }
    }

    /// Whether a drawer thumbnail has been delivered, for tests and the acceptance runner.
    func hasCachedThumbnailForTesting(_ url: URL) -> Bool { thumbnailCache[url] != nil }

    /// The file version the cached thumbnail describes, for tests: whatever is retained must be a
    /// picture of the file that is at that path *now*.
    func cachedThumbnailVersionForTesting(_ url: URL) -> String? {
        thumbnailCache[url]?.version
    }

    @objc private func clearLocalThumbnailCache() {
        thumbnailCacheGeneration &+= 1
        thumbnailCache.removeAll()
        thumbnailRetryQueued.removeAll()
        folderBrowser?.clearCachedThumbnails(reloadVisible: viewerMode == .folderBrowser)
        if folderBrowser == nil { cancelGalleryThumbnails() }
    }

    private func requestThumbnail(at index: Int, for item: FolderItem) {
        guard folderRequestsEnabled, thumbnailCache[item.url] == nil else { return }
        guard inFlightThumbnails[item.url] == nil else {
            // One request per URL at a time. The retry is queued and only started if this request
            // turns out to have produced a placeholder.
            thumbnailRetryQueued.insert(item.url)
            return
        }
        let generation = thumbnailCacheGeneration
        thumbnailRequestCount += 1
        thumbnailRequestsPerURL[item.url, default: 0] += 1
        activeThumbnailRequests += 1
        activeThumbnailRequestsPerURL[item.url, default: 0] += 1
        maxConcurrentThumbnailRequestsPerURL = max(maxConcurrentThumbnailRequestsPerURL,
                                                   activeThumbnailRequestsPerURL[item.url] ?? 0)
        inFlightThumbnails[item.url] = Task { [weak self] in
            guard let self else { return }
            let source = ViewerSource(item.url)
            // `nil` leaves the cell as a placeholder: an oversized neighbour is not
            // worth a full-stream decode for a 300 px cell.
            let image = Task.isCancelled ? nil : await self.thumbnailImage(for: item)
            let current = !Task.isCancelled && generation == self.thumbnailCacheGeneration && source.isCurrent
            self.finishThumbnailRequest(item, image: current ? image : nil, version: source.version.versionToken)
        }
    }

    /// Clears the request state first, so a queued retry can start immediately rather than being
    /// deferred behind the request that just ended.
    private func finishThumbnailRequest(_ item: FolderItem, image: CGImage?, version: String) {
        // Consumed by every completion, successful or not: the queued retry describes "this item had
        // no bitmap yet", and once a request has completed there is nothing left for it to do. The
        // success path used to return before this line, leaving the entry set so a later state could
        // fire it against a request that had already been answered.
        let hadQueuedRetry = thumbnailRetryQueued.remove(item.url) != nil
        inFlightThumbnails[item.url] = nil
        activeThumbnailRequests -= 1
        activeThumbnailRequestsPerURL[item.url, default: 0] -= 1
        if let image {
            // A delivery for a file the list no longer holds is a picture nothing can show: it used
            // to be retained until the next trim, which is how emptying the folder left entries
            // behind (measured: seven of them, still 2.4 MiB).
            if listedURLs.contains(item.url) {
                thumbnailDeliverySequence += 1
                thumbnailCache[item.url] = DrawerThumbnail(
                    image: image, version: version,
                    sequence: thumbnailDeliverySequence)
            }
            // Delivered by URL: the row captured when the request started may now belong to a
            // different item.
            if !drawer.updateThumbnail(for: item.url, image: image) {
                thumbnailStaleDeliveriesIgnored += 1
            }
            trimThumbnailCacheToWindow()
            return
        }
        guard hadQueuedRetry else { return }
        // The retry exists for one situation: the current item had no bitmap when it was first asked
        // for, and now it does. Once the user has moved to another item that situation is gone, and
        // starting the request again would only decode a placeholder nobody is waiting for.
        guard session.currentItem?.url == item.url else {
            thumbnailRetryDroppedBecauseNoLongerCurrent += 1
            return
        }
        guard viewerState.currentImage != nil,
              let index = session.items.firstIndex(where: { $0.url == item.url }) else { return }
        requestThumbnail(at: index, for: item)
    }

    /// Row size for a drawer cell thumbnail.
    static let drawerThumbnailPixelSize = 300

    /// Where a drawer cell's thumbnail comes from.
    ///
    /// The item on screen is served from the bitmap already decoded for the canvas:
    /// re-opening the source for its own cell would re-read the entire compressed
    /// stream (measured 18.7–19.9 s for the investigation image) to fill a cell a few
    /// dozen points wide. Non-current items keep the file-based pipeline, except
    /// oversized ones, which stay placeholders — a 300 px thumbnail of such a file
    /// costs the same whole-stream decode, and a drawer full of them would start one
    /// per visible row.
    /// Internal rather than private so the policy can be tested without a laid-out
    /// drawer: a windowless test never creates cells, so it would never issue a
    /// thumbnail request and could "pass" while proving nothing.
    func thumbnailImage(for item: FolderItem) async -> CGImage? {
        if let hook = thumbnailPauseHook { await hook() }
        guard !Task.isCancelled else { return nil }
        // The *displayed* file, not the selected one: a selection that has moved onto a file still
        // decoding would otherwise be shown the previous picture's pixels.
        if case let .displayed(source) = loadState, source.url == item.url, source.isCurrent,
           let bitmap = viewerState.currentImage {
            return await thumbnails.preview(from: bitmap, maxPixelSize: Self.drawerThumbnailPixelSize)
        }
        if await probe.isOversized(item.url) {
            // Before giving up on a whole-stream decode, take macOS's own thumbnail if it has one:
            // measured 23 ms from its cache against 18–23 s to decode the file.
            return await thumbnails.systemThumbnail(for: item.url,
                                                    maxPixelSize: Self.drawerThumbnailPixelSize)
        }
        return try? await thumbnails.thumbnail(for: item.url, maxPixelSize: Self.drawerThumbnailPixelSize)
    }

    /// One delivered drawer thumbnail: the image and the version of the file it was decoded from.
    ///
    /// The version is what keeps a replaced file from being shown its predecessor's pixels, and
    /// keeping it *here* rather than re-reading the file per row is what makes the check affordable.
    private struct DrawerThumbnail {
        let image: CGImage
        let version: String
        /// Delivery order, so a trim keeps the newest pictures when it has to choose.
        let sequence: Int
    }

    /// Monotonic delivery counter for `DrawerThumbnail.sequence`.
    private var thumbnailDeliverySequence = 0

    /// Drawer thumbnails, bounded to the rows the drawer is showing. See
    /// `trimThumbnailCacheToWindow` and `pruneThumbnailCache`.
    private var thumbnailCache: [URL: DrawerThumbnail] = [:]
    /// The URLs the drawer can show right now, so a delivery that arrives after the list moved on
    /// is discarded instead of being retained for a row that no longer exists.
    private var listedURLs: Set<URL> = []

    /// Releases drawer thumbnails outside the rows the drawer is showing (plus its prefetch band).
    ///
    /// The floor of 48 keeps a small drawer from churning through re-decodes as it scrolls; above
    /// it the cache is cut back to exactly the window. This is the same shape as the gallery's own
    /// delivered window, and for the same reason: a per-window view of a folder-sized list must not
    /// retain the folder. Measured before this: 200 thumbnails ≈ 69 MiB, still held after the list
    /// was emptied.
    private func trimThumbnailCacheToWindow() {
        let window = drawer.thumbnailWindow
        // A drawer with nothing visible (closed, or a window that has not laid out yet) has no
        // window to keep — but it still must not keep the folder. It falls back to a small floor:
        // bounded, and cheap to refill when the drawer is opened again.
        let countCap = window.isEmpty
            ? Self.closedDrawerThumbnailLimit
            : max(Self.minimumDrawerThumbnailLimit, window.count * 2)
        let totalBytes = thumbnailCacheBytesForTesting
        guard thumbnailCache.count > countCap
                || totalBytes > Self.drawerThumbnailByteBudget else { return }

        let keep = Set(window.compactMap { index -> URL? in
            session.items.indices.contains(index) ? session.items[index].url : nil
        })
        // The picture a visible row is showing is never evicted, whatever the budget says: blanking
        // a row the user is looking at is a visible regression, and the window is bounded by the
        // viewport rather than by the folder.
        var survivors = thumbnailCache.filter { keep.contains($0.key) }
        var retainedBytes = survivors.values.reduce(0) { $0 + Self.byteCost(of: $1.image) }
        let rest = thumbnailCache
            .filter { !keep.contains($0.key) }
            .sorted { $0.value.sequence > $1.value.sequence }
        for (url, entry) in rest {
            let cost = Self.byteCost(of: entry.image)
            guard survivors.count < countCap,
                  retainedBytes + cost <= Self.drawerThumbnailByteBudget else { break }
            survivors[url] = entry
            retainedBytes += cost
        }
        guard survivors.count != thumbnailCache.count else { return }
        thumbnailCache = survivors
    }

    /// A decoded bitmap's real byte size, which is what the budget is denominated in — the row's
    /// `width × height × 4` is an estimate that ignores row padding.
    private static func byteCost(of image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }

    /// Byte ceiling for drawer thumbnails, whatever the row count says. Thumbnails are decoded at
    /// 300 pt, so a large folder's window is still megabytes: measured at 351 KiB per 300×300
    /// picture, the count window alone is ~20 MiB.
    private static let drawerThumbnailByteBudget = 24 * 1024 * 1024
    private static let minimumDrawerThumbnailLimit = 48
    private static let closedDrawerThumbnailLimit = 16

    /// Drops drawer thumbnails the new list cannot show: files that are gone, and files whose bytes
    /// changed at the same path since the thumbnail was decoded.
    ///
    /// Called before the drawer is rebuilt, so the cells that are about to be created ask for a
    /// fresh thumbnail instead of being handed the old file's pixels.
    private func pruneThumbnailCache() {
        listedURLs = Set(session.items.map(\.url))
        // Nothing retained, nothing to check: important on a folder of tens of thousands of items,
        // where building the membership set is proportional to the list.
        guard !thumbnailCache.isEmpty else { return }
        guard !session.items.isEmpty else {
            thumbnailCache.removeAll()
            return
        }
        thumbnailCache = thumbnailCache.filter { url, delivered in
            guard listedURLs.contains(url) else { return false }
            return delivered.version == SourceFileIdentity.read(at: url).versionToken
        }
    }
    private var inFlightThumbnails: [URL: Task<Void, Never>] = [:]
    /// Retries that arrived while a request was already running for the same URL. Starting a second
    /// request instead is what the state machine has to prevent.
    private var thumbnailRetryQueued: Set<URL> = []
    private var activeThumbnailRequests = 0
    private var activeThumbnailRequestsPerURL: [URL: Int] = [:]
    private var thumbnailRequestsPerURL: [URL: Int] = [:]
    private var maxConcurrentThumbnailRequestsPerURL = 0
    private var thumbnailStaleDeliveriesIgnored = 0
    private(set) var thumbnailRetryDroppedBecauseNoLongerCurrent = 0

    /// Test-only: awaited at the start of `thumbnailImage(for:)` so a test can hold a request open.
    var thumbnailPauseHook: (() async -> Void)?

    struct ThumbnailRequestDiagnostics: Equatable {
        var requests = 0
        /// Requests running right now, across all URLs.
        var active = 0
        var retryQueued = 0
        /// The highest number of concurrent requests ever observed for a single URL.
        var maxConcurrentPerURL = 0
        var staleDeliveriesIgnored = 0
        /// Queued retries dropped because the user had moved to another item by the time the
        /// placeholder result came back.
        var retryDroppedNotCurrent = 0
    }

    func thumbnailRequestDiagnostics() -> ThumbnailRequestDiagnostics {
        ThumbnailRequestDiagnostics(requests: thumbnailRequestCount,
                                    active: activeThumbnailRequests,
                                    retryQueued: thumbnailRetryQueued.count,
                                    maxConcurrentPerURL: maxConcurrentThumbnailRequestsPerURL,
                                    staleDeliveriesIgnored: thumbnailStaleDeliveriesIgnored,
                                    retryDroppedNotCurrent: thumbnailRetryDroppedBecauseNoLongerCurrent)
    }

    // MARK: - Chrome visibility

    /// The shared chrome tick, for tests that check the surfaces share it.
    var chromeTimerForTesting: Timer? { chromeTimer }

    /// Stops the chrome tick. A closed viewer must not keep a repeating timer alive: it is
    /// scheduled on the main run loop, which retains it, so without this every window this process
    /// ever closed would leave a timer waking the run loop ten times a second forever. Measured in
    /// the test suite, where a hundred viewers' worth of dead timers made late tests time out.
    func stopChromeTimer() {
        chromeTimer?.invalidate()
        chromeTimer = nil
    }

    public override func viewWillDisappear() {
        super.viewWillDisappear()
        stopChromeTimer()
    }

    private func startChromeTimer() {
        chromeTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickChrome() }
        }
        RunLoop.main.add(timer, forMode: .common)
        chromeTimer = timer
    }

    private func tickChrome() {
        guard isViewLoaded else { return }
        syncChromePresence()
        _ = chrome.update(at: Date().timeIntervalSinceReferenceDate)
        // Compared against what was last *applied*, not against the model's own before/after
        // diff: another entry point (an image load marking the HUD as described) can change the
        // model between ticks, and a diff taken after that change cannot see it. Measured as a
        // HUD that never appeared at all, because the load had already set `visible` before the
        // tick that was supposed to apply it.
        guard chrome.snapshot != appliedChromeSnapshot else { return }
        applyChromeVisibility()
    }

    /// The dock, the HUD and the navigation controls all need to know whether there is an image;
    /// every entry point that reads a chrome decision tells them first. Each model keeps its own
    /// copy of that fact and its own rule about what to do with it.
    private func syncChromePresence() {
        let now = Date().timeIntervalSinceReferenceDate
        let hasImage = viewerState.currentImage != nil
        let zoomed = hasImage && canvas.viewport.isZoomedIn
        if chrome.isZoomedIn != zoomed { chrome.setZoomedIn(zoomed, at: now) }
        chrome.toolDock.setHasImage(hasImage, at: now)
        chrome.navigation.setHasImage(hasImage, at: now)
        // A first image has no previous and a last one has no next, so the control is not merely
        // disabled: it is not there.
        chrome.navigation.setAvailable(previous: session.canGoPrevious, next: session.canGoNext)
        toolDock.setNavigationAvailable(previous: session.canGoPrevious, next: session.canGoNext)
        floatingNavigation.setAvailable(previous: chrome.navigation.previous.available,
                                        next: chrome.navigation.next.available)
    }

    /// The two strips that reveal the titlebar, in root coordinates. Zone A sits over the real
    /// traffic-light controls, zone B is the rest of the top strip.
    var titlebarRevealZones: (a: CGRect, b: CGRect) {
        let lights = (view.window as? ViewerWindow)?.trafficLightsFrame
            .map { rootView.convert($0, from: nil) }
        var bounds = rootView.bounds
        if let window = view.window {
            let top = rootView.convert(CGPoint(x: 0, y: window.frame.height), from: nil).y
            bounds.size.height = max(bounds.height, top - bounds.minY)
        }
        return TitlebarZoneGeometry.zones(in: bounds, trafficLights: lights)
    }

    /// A focus-follows-mouse utility may activate the window without sending a click.
    func restoreImageInputFocus() { rootView.restoreCanvasFirstResponder() }

    /// Fired when the window needs the titlebar mode applied to it (the window does not exist yet
    /// when the view loads).
    public var onTitlebarModeNeeded: (() -> Void)?

    /// Applies the settings' titlebar mode to the window this view is in. Public because the window
    /// controller calls it once the window exists.
    public func applyTitlebarModeForWindow() { applyTitlebarMode() }

    /// The window's own state changed in a way that affects the titlebar: re-apply the mode and the
    /// current state, and re-evaluate the reasons not to hide.
    func windowTitlebarContextChanged() {
        guard let window = view.window as? ViewerWindow else { return }
        window.applyTitlebarMode(effectiveTitlebarMode())
        appliedTitlebarState = nil
        refreshTitlebarBlocks()
        applyTitlebarVisibility()
        rootView.refreshWindowBoundaryTracking()
        // A resize or full-screen transition can give the merged browser header a new height.
        if viewerMode == .folderBrowser { alignBrowserToolbarWithTitlebar() }
        _ = window.titlebarState
    }

    /// While the folder browser is up, the titlebar is pinned visible: the browser is a working
    /// mode with its own top bar, and auto-hide would leave its toolbar under a bar that can hide
    /// on top of it (or floating controls over it). The pin is a momentary mode statement, reset
    /// when the browser leaves; it never changes the user's setting.
    private var isFolderBrowserPinningTitlebar = false

    private func effectiveTitlebarMode() -> ViewerWindow.TitlebarMode {
        isFolderBrowserPinningTitlebar
            ? .alwaysVisible
            : ViewerWindow.TitlebarMode(settings.titlebar)
    }

    /// Recomputes the reasons the titlebar must stay: a drag in progress, a sheet, native full
    /// screen. Called on every window event that can change one of them.
    func refreshTitlebarBlocks() {
        guard let window = view.window else { return }
        let now = Date().timeIntervalSinceReferenceDate
        chrome.titlebar.setBlocked(.sheet, window.attachedSheet != nil, at: now)
        chrome.titlebar.setBlocked(.fullScreen, window.styleMask.contains(.fullScreen), at: now)
        if window.styleMask.contains(.fullScreen), let viewerWindow = window as? ViewerWindow {
            // The system owns the top strip in full screen.
            viewerWindow.restoreSystemTitlebarControl()
        }
    }

    func setTitlebarBlocked(_ reason: TitlebarVisibilityModel.BlockReason, _ blocked: Bool) {
        chrome.titlebar.setBlocked(reason, blocked, at: Date().timeIntervalSinceReferenceDate)
        if !blocked { chrome.titlebar.update(at: Date().timeIntervalSinceReferenceDate) }
        applyTitlebarVisibility()
    }

    /// The window moved again; the drag is still going. The block lifts a beat after the last move,
    /// which is the closest AppKit offers to "the drag ended" without swallowing the mouse.
    func titlebarDragDidContinue() {
        titlebarDragEndWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.setTitlebarBlocked(.windowDrag, false)
            }
        }
        titlebarDragEndWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private var titlebarDragEndWorkItem: DispatchWorkItem?

    /// Applies the titlebar mode from the settings. Switching modes relayouts the window (the
    /// content stops or starts reaching the top edge), so the viewport is re-fitted around the new
    /// area exactly as a drawer pin does — Fit stays Fit, a manual zoom keeps its level.
    private func applyTitlebarMode() {
        guard let window = view.window as? ViewerWindow else { return }
        window.showsFilename = settings.showTopFilename
        let mode = effectiveTitlebarMode()
        guard window.titlebarMode != mode else { return }
        let previousCenter = canvas.viewport.normalizedCenter
        let wasAtFit = canvas.viewport.isAtFit
        window.applyTitlebarMode(mode)
        chrome.titlebar.setAlwaysHidden(mode == .alwaysHidden, at: Date().timeIntervalSinceReferenceDate)
        chrome.titlebar.setAutoHiding(mode == .autoHide,
                                    at: Date().timeIntervalSinceReferenceDate)
        chrome.titlebar.update(at: Date().timeIntervalSinceReferenceDate)
        appliedTitlebarState = nil
        view.layoutSubtreeIfNeeded()
        var viewport = canvas.viewport
        viewport.fitScale = ViewportState.fitScale(imagePixels: canvas.displayedPixelSize,
                                                  viewPoints: canvas.bounds.size)
        if wasAtFit {
            viewport.zoomScale = viewport.fitScale
            viewport.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
        } else {
            viewport.normalizedCenter = previousCenter
            viewport.clampCenter(imagePixels: canvas.imagePixelSize,
                                 viewPoints: canvas.bounds.size, backingScale: canvas.backingScale)
        }
        canvas.viewport = viewport
        applyTitlebarVisibility()
    }

    /// The titlebar state the window is currently presenting.
    private var appliedTitlebarState: TitlebarVisibilityModel.State?
    /// Transitions the window actually applied. The acceptance evidence that a pointer sweep does
    /// not re-issue the titlebar's transition is this number not moving.
    var titlebarTransitionCount: Int { (view.window as? ViewerWindow)?.titlebarTransitionCount ?? 0 }



    /// Target-state idempotent, like the dock's: this runs on every pointer move.
    private func applyTitlebarVisibility() {
        guard let window = view.window as? ViewerWindow else { return }
        if drawerLayoutWindow !== window {
            drawerTopConstraint?.isActive = false
            // The image reaches behind an auto-hidden bar, but sidebar rows always stay below
            // the native controls. This changes only the drawer, never the canvas geometry.
            let top = NSLayoutConstraint(item: drawer, attribute: .top, relatedBy: .equal,
                                         toItem: window.contentLayoutGuide, attribute: .top,
                                         multiplier: 1, constant: 0)
            top.isActive = true
            drawerTopConstraint = top
            drawerLayoutWindow = window
        }
        let state = chrome.titlebar.state
        guard appliedTitlebarState != state else { return }
        appliedTitlebarState = state
        window.applyTitlebarState(state)
        // Auto-hide changes only the native bar and its backing, never the canvas area.
        view.layoutSubtreeIfNeeded()
    }

    /// The two canvas-edge strips that reveal the navigation controls, in root coordinates.
    var floatingNavigationRevealZones: (previous: CGRect, next: CGRect) {
        FloatingNavigationView.revealZones(canvasFrame: canvas.frame)
    }

    /// Applies the navigation model to the view, transition-counted like the dock so a pointer
    /// sweep cannot re-issue a fade.
    private func applyNavigationVisibility() {
        let snapshot = chrome.snapshot
        floatingNavigation.setVisible(previous: snapshot.previousNavigation,
                                     next: snapshot.nextNavigation)
        appliedNavigationSnapshot = (snapshot.previousNavigation, snapshot.nextNavigation)
    }

    private var appliedNavigationSnapshot: (previous: Bool, next: Bool)?

    /// The chrome state the views are currently showing, so a tick can tell whether anything
    /// needs re-applying.
    private var appliedChromeSnapshot: ViewerChromeModel.Snapshot?
    /// The dock visibility the views are currently showing, so a repeated request for the same
    /// state does not re-issue the transition.
    private var appliedDockVisible: Bool?

    private func applyChromeVisibility() {
        applyTitlebarVisibility()
        // The folder browser is a mode, not an overlay: while it is up the image mode's chrome is
        // off screen entirely, and the chrome timer — which keeps running — must not bring the dock
        // or the HUD back over the gallery.
        guard viewerMode == .image else { return }
        let snapshot = chrome.snapshot
        appliedChromeSnapshot = snapshot
        let immersive = chrome.immersive
        // The tool dock auto-hides: it follows its own model, which already folds in
        // the pin, the pointer and the immersive state.
        setDockChrome(visible: !immersive && snapshot.toolDock)
        // The HUD auto-hides: it follows its own idle model, which already folds in the image's
        // presence and the immersive state.
        setChrome(drawer, visible: snapshot.drawer && !immersive)
        if !snapshot.minimap { minimap.cancelDrag() }
        setChrome(minimap, visible: snapshot.minimap && !immersive)
        setChrome(infoCard, visible: !immersive && isInfoCardVisible)
        applyNavigationVisibility()
        if immersive { infoCardSuppressed = true } else if infoCardSuppressed {
            // Leaving immersive mode restores whatever the user had open.
            infoCardSuppressed = false
        }
        applyDrawerLayout()
    }

    /// Switches the canvas between "full width" and "right of the drawer" and
    /// re-fits around the new area. Because every consumer reads canvas bounds,
    /// nothing else needs to know about the drawer.
    private func applyDrawerLayout() {
        // An open drawer reserves canvas width; there is no hover-only overlay state left for the
        // drawer to occupy, so the two are the same question.
        let pinned = chrome.drawerOpen
        guard pinned != isDrawerReservingSpace else { return }
        isDrawerReservingSpace = pinned

        // Keep the user's focal point across the re-layout.
        let previousCenter = canvas.viewport.normalizedCenter
        let wasAtFit = canvas.viewport.isAtFit

        // Remove the old leading edge before installing its replacement. Closing the
        // drawer otherwise briefly pins the canvas to both edges and breaks a constraint.
        canvasLeadingToRoot?.isActive = false
        canvasLeadingToDrawer?.isActive = false
        (pinned ? canvasLeadingToDrawer : canvasLeadingToRoot)?.isActive = true
        // The canvas minimum has to fit the tool dock: a pinned drawer in a narrow
        // window would otherwise leave a canvas narrower than the dock, which then
        // overflows it and draws across the sidebar.
        let dockWidth = toolDock.fittingSize.width
        let minimumCanvas = max(Self.minimumCanvasWidth, dockWidth + Self.dockCanvasMargin)
        (view.window as? ViewerWindow)?.applyMinimumSize(drawerWidth: pinned ? currentDrawerWidth : 0,
                                                        minimumCanvasWidth: minimumCanvas)
        view.layoutSubtreeIfNeeded()

        var viewport = canvas.viewport
        viewport.fitScale = ViewportState.fitScale(imagePixels: canvas.displayedPixelSize,
                                                   viewPoints: canvas.bounds.size)
        if wasAtFit {
            // Fit stays Fit, now measured against the smaller area.
            viewport.zoomScale = viewport.fitScale
            viewport.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
        } else {
            // A manual zoom level is preserved; only its clamping is re-evaluated.
            viewport.normalizedCenter = previousCenter
            viewport.clampCenter(imagePixels: canvas.imagePixelSize,
                                 viewPoints: canvas.bounds.size, backingScale: canvas.backingScale)
        }
        canvas.viewport = viewport
    }

    /// Fade in, or fade out and then leave the hit-testing hierarchy. Leaving
    /// `isHidden = false` with `alphaValue = 0` is what made a hidden drawer keep
    /// swallowing pointer events across its whole width.
    private func setChrome(_ chrome: NSView, visible: Bool) {
        let duration = AccessibilityAppearance.chromeFadeDuration
        if visible {
            chrome.isHidden = false
            guard duration > 0, chrome.alphaValue < 1 else {
                chrome.alphaValue = 1
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                chrome.animator().alphaValue = 1
            }
        } else {
            guard duration > 0, chrome.alphaValue > 0 else {
                chrome.alphaValue = 0
                chrome.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                chrome.animator().alphaValue = 0
            }
            // Hiding must not depend on the animation callback: it does not run
            // when the window is off screen or the animation is coalesced, which
            // would leave a transparent-but-interactive surface behind. A timed
            // fallback guarantees the surface leaves the hierarchy.
            let hideDeadline = duration + 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + hideDeadline) { [weak chrome] in
                MainActor.assumeIsolated {
                    // A show may have started in the meantime; only hide if the
                    // surface is still meant to be hidden.
                    guard let chrome, chrome.alphaValue < 0.01 else { return }
                    chrome.isHidden = true
                }
            }
        }
    }

    /// The dock's own transition: it slides a few points towards the bottom edge
    /// while it fades, and leaves the hierarchy once it is out.
    ///
    /// The slide is a layer transform, so the dock's frame never changes and the
    /// canvas keeps exactly the geometry it had while the dock was hidden. Reduce
    /// Motion collapses both the fade and the slide to nothing.
    /// Transitions actually started. The acceptance evidence that a pointer sweep does not
    /// restart the dock's animation is this number not moving.
    private(set) var dockVisibilityTransitionCount = 0

    private func setDockChrome(visible: Bool) {
        // Target-state idempotent. `applyChromeVisibility` runs on every pointer move, and the
        // dock's visibility is derived from the hover model each time; without this guard the
        // fade and the slide were re-issued on every event, so the dock never settled while the
        // pointer was inside its reveal strip.
        guard appliedDockVisible != visible else { return }
        appliedDockVisible = visible
        dockVisibilityTransitionCount += 1
        let reduceMotion = AccessibilityAppearance.reduceMotion
        let duration = AccessibilityAppearance.chromeAnimationDuration(reduceMotion: reduceMotion)
        let offset = ViewerToolDockView.hiddenOffset(reduceMotion: reduceMotion)
        if visible {
            toolDock.isHidden = false
            guard duration > 0 else {
                toolDock.alphaValue = 1
                toolDock.setSlideOffset(0, duration: 0)
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                toolDock.animator().alphaValue = 1
            }
            toolDock.setSlideOffset(0, duration: duration)
        } else {
            guard duration > 0, toolDock.alphaValue > 0 else {
                toolDock.alphaValue = 0
                toolDock.setSlideOffset(offset, duration: 0)
                toolDock.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                toolDock.animator().alphaValue = 0
            }
            toolDock.setSlideOffset(offset, duration: duration)
            // Leaving the hierarchy must not depend on the animation callback: it does
            // not run when the window is off screen, which would leave an invisible
            // but interactive dock over the image.
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.chrome.toolDock.visible,
                          self.toolDock.alphaValue < 0.01 else { return }
                    self.toolDock.isHidden = true
                }
            }
        }
    }

    // MARK: - Pointer zones

    /// Geometry of the hover regions, derived from the live layout so tests and
    /// the app agree on what "the left edge" means.
    var zoneGeometry: ViewerZoneGeometry {
        ViewerZoneGeometry(topBarHeight: 0,
                           drawerWidth: drawerWidthConstraint?.constant ?? ThumbnailDrawerView.minimumWidth)
    }

    /// Drawer hit region in root coordinates. A pinned drawer owns exactly the
    /// space it reserves; an unpinned one is only reachable while it is open.
    var drawerRegion: CGRect {
        CGRect(x: 0, y: 0, width: currentDrawerWidth, height: rootView.bounds.height)
    }

    var currentDrawerWidth: CGFloat {
        drawerWidthConstraint?.constant ?? ThumbnailDrawerView.minimumWidth
    }

    /// The invisible strip that reveals the unpinned dock, in root coordinates.
    /// Derived from the live dock frame, so it follows the pill when the drawer is
    /// pinned and the canvas moves.
    var toolDockRevealZone: CGRect {
        ViewerToolDockView.revealZone(dockFrame: toolDock.frame, in: rootView.bounds)
    }

    /// The dock's state, for diagnostics and tests.
    var toolDockVisibilityForTesting: (visible: Bool, pointerInZone: Bool, pinned: Bool,
                                       hasImage: Bool) {
        (chrome.toolDock.visible, chrome.toolDock.pointerInZone, chrome.toolDock.pinned,
         chrome.toolDock.hasImage)
    }

    /// This region remains discoverable even after the view has faded out. Extend
    /// through the outer margins so aiming at the corner also works. Hidden views
    /// never participate in click hit-testing.
    private var minimapRevealZone: CGRect {
        guard !minimap.frame.isEmpty else { return .zero }
        return CGRect(x: minimap.frame.minX, y: canvas.frame.minY,
                      width: canvas.frame.maxX - minimap.frame.minX,
                      height: minimap.frame.maxY - canvas.frame.minY)
            .insetBy(dx: -0.5, dy: -0.5)
    }

    func endMinimapInteraction() {
        minimap.cancelDrag()
        chrome.setMinimapEngaged(false, at: Date().timeIntervalSinceReferenceDate)
    }

    func zone(forRootPoint point: CGPoint) -> ViewerPointerZone {
        zoneGeometry.zone(for: point, in: rootView.bounds,
                          drawerVisible: chrome.drawerVisible,
                          minimapRect: minimap.isHidden ? nil : minimap.frame)
    }

    /// Entry point for pointer movement, whether it came from real AppKit
    /// tracking or from a test driving the same production path.
    func handlePointer(atRootPoint point: CGPoint) {
        let now = Date().timeIntervalSinceReferenceDate
        chrome.pointerMoved(at: now)
        syncChromePresence()
        let overMinimap = viewerMode == .image && minimapRevealZone.contains(point)
        chrome.setMinimapEngaged(overMinimap || minimap.isDraggingViewport, at: now)
        chrome.toolDock.setPointer(inZone: toolDockRevealZone.contains(point), at: now)
        let zones = floatingNavigationRevealZones
        chrome.navigation.setPointer(previousSide: zones.previous.contains(point),
                                     nextSide: zones.next.contains(point), at: now)
        let titlebarZones = titlebarRevealZones
        chrome.titlebar.setPointer(inTrafficLightsZone: titlebarZones.a.contains(point),
                                   inTitlebarZone: titlebarZones.b.contains(point), at: now)
        chrome.navigation.pointerOnPrevious = floatingNavigation.previousControl.frame
            .insetBy(dx: -6, dy: -6)
            .contains(rootView.convert(point, to: floatingNavigation))
        chrome.navigation.pointerOnNext = floatingNavigation.nextControl.frame
            .insetBy(dx: -6, dy: -6)
            .contains(rootView.convert(point, to: floatingNavigation))

        switch zone(forRootPoint: point) {
        case .topChrome:
            // No chrome lives at the top any more; the standard titlebar is AppKit's.
            break
        case .drawerSurface:
            // The pointer being over the drawer is activity, nothing more: it cannot open or
            // close anything.
            chrome.pointerOverDrawer(at: now)
        case .minimapSurface, .canvas:
            break
        }

        chrome.update(at: now)
        applyChromeVisibility()
    }

    /// Real mouse events arrive at the root view; this stays for the acceptance
    /// runner and for tests that need to drive the same code path.
    func simulatePointer(atWindowPoint point: NSPoint) {
        handlePointer(atRootPoint: rootView.convert(point, from: nil))
    }

    // MARK: - Commands

    public func isCommandAvailable(_ command: ViewerCommand) -> Bool {
        switch command {
        case .nextImage: return session.canGoNext
        case .previousImage: return session.canGoPrevious
        case .randomImage: return session.items.count > 1
        case .firstImage: return (session.currentIndex ?? 0) > 0
        case .lastImage: return session.currentIndex.map { $0 < session.items.count - 1 } ?? false
        case .copyImage:
            guard viewerMode == .image, let item = session.currentItem,
                  viewerState.currentImage != nil else { return false }
            return loadState == .displayed(ViewerSource(item.url))
        case .copyFilePath, .revealInFinder: return session.currentItem != nil
        case .moveToTrash, .moveToTrashWithoutConfirmation: return trashTarget != nil
        case .open, .openFolder, .settings, .close, .toggleFullScreen, .toggleAlwaysOnTop:
            return true
        case .browseFolder, .toggleThumbnailDrawer, .toggleSortDirection:
            return session.directory != nil
        default: return viewerState.currentImage != nil && viewerMode == .image
        }
    }

    public func perform(_ command: ViewerCommand) {
        switch command {
        case .nextImage:
            pendingDirection = .forward
            session.goNext()
        case .previousImage:
            pendingDirection = .backward
            session.goPrevious()
        case .firstImage:
            pendingDirection = .backward
            session.goFirst()
        case .lastImage:
            pendingDirection = .forward
            session.goLast()
        case .zoomIn:
            canvas.zoomBy(factor: ViewerToolDockView.zoomStep)
        case .zoomOut:
            canvas.zoomBy(factor: 1 / ViewerToolDockView.zoomStep)
        case .zoomToFit:
            // A zoom command is a user choice too, so a load that lands afterwards keeps it.
            userMovedViewportWhileLoading = true
            canvas.setZoomToFit()
        case .zoomToFitWidth:
            userMovedViewportWhileLoading = true
            canvas.setZoomToFitWidth()
        case .zoomActualPixels:
            userMovedViewportWhileLoading = true
            canvas.setZoomToActualPixels()
        case .zoomDoubleFit:
            userMovedViewportWhileLoading = true
            canvas.toggleFitAndDoubleFit()
        case .rotateClockwise:
            canvas.rotateClockwise()
        case .rotateCounterClockwise:
            canvas.rotateCounterClockwise()
        case .toggleMirror:
            canvas.toggleMirror()
        case .randomImage:
            pendingDirection = .unknown
            session.goRandom()
        case .copyFilePath:
            guard let url = session.currentItem?.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        case .revealInFinder:
            guard let url = session.currentItem?.url else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .toggleAlwaysOnTop:
            guard let window = view.window else { return }
            window.level = window.level == .floating ? .normal : .floating
        case .openFolder:
            NSApp.sendAction(#selector(AppDelegate.openFolder(_:)), to: NSApp.delegate, from: self)
        case .moveToTrash:
            requestMoveCurrentToTrash()
        case .moveToTrashWithoutConfirmation:
            moveCurrentToTrash()
        case .togglePlayback:
            if viewerState.isAnimated {
                viewerState.togglePlayback()
            } else {
                pendingDirection = .forward
                session.goNext()
            }
        case .nextPage:
            goToPage(+1)
        case .previousPage:
            goToPage(-1)
        case .toggleImmersive:
            chrome.setImmersive(!chrome.immersive, at: Date().timeIntervalSinceReferenceDate)
            viewerState.toggleImmersive()
            applyChromeVisibility()
        case .toggleThumbnailDrawer:
            // The command is the menu/keyboard spelling of the left-column button, so it follows the
            // same routing: in the gallery the left column is the folder tree, and the drawer is not
            // on screen there at all. Toggling the hidden drawer instead changed state the user
            // could not see — measured as `drawerOpen false → true` while the browser was up, with
            // the change only appearing after going back to the image.
            toggleLeftColumn()
        case .showImageInfo:
            showImageInfo()
        case .toggleSortDirection:
            session.changeSort(direction: session.sortDirection == .ascending ? .descending : .ascending)
        case .copyImage:
            copyImageToPasteboard()
        case .browseFolder:
            enterFolderBrowser()
        case .close:
            view.window?.performClose(nil)
        case .toggleFullScreen:
            view.window?.toggleFullScreen(nil)
        case .open:
            NSApp.sendAction(#selector(AppDelegate.openDocument(_:)), to: NSApp.delegate, from: self)
        case .settings:
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: NSApp.delegate, from: self)
        }
    }

    private func goToPage(_ delta: Int) {
        guard viewerMode == .image, viewerState.isMultiPage, let descriptor = viewerState.descriptor,
              let item = session.currentItem, loadState == .displayed(ViewerSource(item.url)) else { return }
        let next = (pendingPageIndex ?? viewerState.pageIndex) + delta
        guard (0..<descriptor.pageCount).contains(next) else { return }
        // Pages use the same versioned, bounded publication path as the initial image. Keep
        // the committed page and its metadata intact until the new page actually arrives.
        pendingPageIndex = next
        var target = currentDecodeTarget()
        target.pageIndex = next
        startDecode(url: item.url, previous: nil, next: nil, direction: .unknown, target: target)
    }

    /// Non-modal error surface: shown inline, recorded in state, cleared by the
    /// next successful image load.
    private func presentTransientError(_ message: String) {
        viewerState.errorMessage = message
        errorLabel.stringValue = message
        errorLabel.isHidden = false
    }

    private var pendingTrashConfirmation = false
    var trashFile: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// Recheck at dispatch too. Keyboard, dock and context actions can bypass menu validation.
    private var trashTarget: ViewerSource? {
        guard folderRequestsEnabled, !pendingTrashConfirmation, let item = session.currentItem,
              pendingDirectOpenURL == nil || (folderReadFailure != nil && pendingDirectOpenURL == item.url),
              let source = viewerMode == .image ? loadState.resolved : gallerySelection,
              source.url == item.url, source.version.exists, source.isCurrent else { return nil }
        return source
    }

    private func requestMoveCurrentToTrash() {
        guard let confirmed = trashTarget, let item = session.currentItem else { return }
        guard settings.confirmBeforeTrash else {
            moveCurrentToTrash()
            return
        }
        let alert = NSAlert()
        alert.messageText = "将“\(item.displayName)”移到废纸篓？"
        alert.informativeText = "可以从废纸篓恢复。"
        if let shortcut = ShortcutStore.shared.shortcut(for: .moveToTrashWithoutConfirmation) {
            alert.informativeText += "\(shortcut.displayString) 会直接移到废纸篓。"
        }
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard let window = view.window else { return }
        pendingTrashConfirmation = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.pendingTrashConfirmation = false
            guard response == .alertFirstButtonReturn,
                  self.session.currentItem?.id == item.id else { return }
            guard self.trashTarget == confirmed else {
                self.presentTransientError("文件已发生变化，请重新确认移到废纸篓。")
                return
            }
            self.moveCurrentToTrash()
        }
    }

    private func moveCurrentToTrash() {
        guard let target = trashTarget, let item = session.currentItem else { return }
        do {
            try trashFile(target.url)
        } catch {
            // A failed Trash keeps the current item and leaves the viewer usable.
            presentTransientError("无法移到废纸篓：\(error.localizedDescription)")
            return
        }
        errorLabel.isHidden = true
        viewerState.errorMessage = nil
        switch settings.deleteFollowUp {
        case .smart:
            // Prefer the next image, then the previous one, then empty.
            session.removeCurrentWithSmartSelection(identity: item.id)
        case .stayInPlace:
            // Keep the position in the list rather than following a neighbour.
            session.removeCurrentKeepingPosition(identity: item.id)
        }
    }

    /// Toggles the in-viewer information card. No window is ever created for it.
    private func showImageInfo() {
        guard viewerState.metadata != nil else { return }
        setInfoCardVisible(!isInfoCardVisible)
    }

    func setInfoCardVisible(_ visible: Bool) {
        isInfoCardVisible = visible
        if visible { refreshInfoCard() }
        applyChromeVisibility()
    }

    /// Keeps the card in step with the current image; the card scrolls internally
    /// and is capped to a fraction of the canvas rather than the whole window.
    private func refreshInfoCard() {
        infoCard.update(metadata: viewerState.metadata, descriptor: viewerState.descriptor)
        let maximum = max(80, canvas.bounds.height * ImageInfoCardView.maximumHeightFraction)
        let target = min(maximum, CGFloat(infoCard.rowCount) * 22 + 44)
        infoCardHeightConstraint?.constant = target
        infoCardHeightConstraint?.isActive = isInfoCardVisible
    }

    // MARK: - Chrome refresh

    /// The picture's pixel size goes to the window's titlebar accessory; the file name is the window's
    /// own title, which the native bar draws.
    private func refreshTitlebarReadout() {
        if let size = viewerState.descriptor?.displayPixelSize, size.width > 0, size.height > 0 {
            onSizeReadoutChanged?("\(Int(size.width)) × \(Int(size.height))")
        } else {
            onSizeReadoutChanged?("")
        }
        // The dock's readouts come from the same two sources: one viewport and one folder session, so
        // the two surfaces can never disagree about either number.
        toolDock.setZoomPercent(canvas.viewport.zoomPercent)
        toolDock.setPosition(session.positionDescription)
    }

    /// Viewport-only update: panning and zooming move the rectangle and must never
    /// regenerate the preview bitmap.
    private func refreshMinimap() {
        guard viewerState.currentImage != nil else { return }
        minimap.visibleNormalizedRect = canvas.viewport.visibleNormalizedRect(
            imagePixels: canvas.imagePixelSize, viewPoints: canvas.bounds.size
        )
    }

    /// Image-change update: builds the navigator preview once per displayed image,
    /// as a bounded downsample rather than a re-sample of the full source.
    /// The navigator takes the shape of the image it describes, within clamps so an
    /// extreme aspect does not turn it into a sliver.
    private func applyNavigatorSize(for pixelSize: CGSize) {
        let size = NavigatorView.size(forImagePixels: pixelSize, maximum: NavigatorView.defaultSize)
        guard minimapSizeConstraints.count == 2 else { return }
        minimapSizeConstraints[0].constant = size.width
        minimapSizeConstraints[1].constant = size.height
        view.layoutSubtreeIfNeeded()
    }

    private func regenerateNavigatorPreview() {
        guard let image = viewerState.currentImage, let descriptor = viewerState.descriptor else {
            minimap.setPreviewImage(nil)
            return
        }
        // Source geometry, never the bitmap's own pixels: a bounded proxy is
        // smaller than the source it stands for.
        applyNavigatorSize(for: descriptor.displayPixelSize)
        let maxPixel = NavigatorView.previewPixelSize
        navigatorPreviewTask?.cancel()
        navigatorPreviewTask = Task { [weak self, thumbnails] in
            let preview = await thumbnails.preview(from: image, maxPixelSize: maxPixel)
            guard let self, !Task.isCancelled, self.viewerState.currentImage === image else { return }
            self.minimap.setPreviewImage(preview)
            self.refreshMinimap()
        }
    }

    // MARK: - Diagnostics

    /// Read-only chrome state used by the in-app acceptance runner.
    struct ChromeSnapshot {
        var top: Bool
        var bottom: Bool
        /// Whether each floating navigation control is being shown.
        var previousNavigation: Bool
        var nextNavigation: Bool
        /// The auto-hiding titlebar's state, three-valued.
        var titlebar: TitlebarVisibilityModel.State
        var drawer: Bool
        var minimap: Bool
        var drawerRows: Int
        /// Canvas width the open drawer reserves. Zero when the canvas has the full width.
        var drawerReservedWidth: CGFloat
        var drawerWidth: CGFloat
        var canvasFrame: NSRect
        var zoomScale: CGFloat
        var fitScale: CGFloat
        /// True when the chrome surfaces are rendered with native Liquid Glass.
        var usesNativeSurface: Bool
        // View references so tests can prove the hover UI lives inside the one
        // viewer window instead of in its own window.
        var canvasView: NSView
        var drawerView: NSView
        var minimapView: NSView
        var topBarView: NSView
        var isAnimationTimerActive: Bool
        /// Number of animation clocks this viewer is driving; must never exceed 1.
        var activeAnimationClocks: Int
    }

    var chromeSnapshot: ChromeSnapshot {
        ChromeSnapshot(
            top: (view.window as? ViewerWindow).map { $0.titlebarState == .full } ?? false,
            bottom: false,
            previousNavigation: chrome.snapshot.previousNavigation,
            nextNavigation: chrome.snapshot.nextNavigation,
            titlebar: chrome.snapshot.titlebar,
            drawer: chrome.snapshot.drawer, minimap: chrome.snapshot.minimap,
            drawerRows: drawer.visibleRowCount,
            drawerReservedWidth: isDrawerReservingSpace ? currentDrawerWidth : 0,
            drawerWidth: currentDrawerWidth,
            canvasFrame: canvas.frame,
            zoomScale: canvas.viewport.zoomScale,
            fitScale: canvas.viewport.fitScale,
            usesNativeSurface: toolDock.usesNativeGlass || drawer.usesNativeGlass
                || toolDock.usesNativeGlass || infoCard.usesNativeGlass,
            canvasView: canvas,
            drawerView: drawer,
            minimapView: minimap,
            topBarView: toolDock,
            isAnimationTimerActive: animationTimer != nil || animationDisplayLink != nil,
            activeAnimationClocks: animationTimer == nil && animationDisplayLink == nil ? 0 : 1
        )
    }

    func simulateImmersive(_ value: Bool) {
        chrome.setImmersive(value, at: Date().timeIntervalSinceReferenceDate)
        applyChromeVisibility()
    }

    func simulateZoomActivity() {
        chrome.zoomActivity(at: Date().timeIntervalSinceReferenceDate)
        chrome.setZoomedIn(canvas.viewport.isZoomedIn, at: Date().timeIntervalSinceReferenceDate)
        applyChromeVisibility()
    }

    // MARK: - Key handling

    public override func keyDown(with event: NSEvent) {
        // Escape is the browser's back key, and it takes precedence over the image mode's own
        // Escape behaviour: leaving a mode is not the same gesture as leaving immersive mode, and
        // the browser is the mode the user is in.
        if event.keyCode == 53, viewerMode == .folderBrowser {
            leaveFolderBrowser()
            return
        }
        if let command = ShortcutStore.shared.command(matching: event) {
            perform(command)
            return
        }
        switch event.keyCode {
        case 53: // Escape leaves immersive mode first, then is ignored.
            if chrome.immersive {
                chrome.setImmersive(false, at: Date().timeIntervalSinceReferenceDate)
                viewerState.toggleImmersive()
                applyChromeVisibility()
            }
        case 36: // Return opens the current item, which is what it means in the gallery.
            if viewerMode == .folderBrowser { leaveFolderBrowser() }
        default:
            super.keyDown(with: event)
        }
    }
}


// MARK: - Folder browser host

/// The folder browser reaches the viewer through this, and through nothing else: it cannot see the
/// canvas, the dock, the drawer or the chrome model. That is what "the two modes do not share a
/// presentation hierarchy" means in code rather than in a comment.
extension ViewerViewController: FolderBrowserHost {

    var galleryLayoutKind: GalleryLayoutKind {
        get { galleryLayoutKindStorage }
        set { galleryLayoutKindStorage = newValue }
    }

    var galleryThumbnailSize: CGFloat {
        get { galleryThumbnailSizeStorage }
        set { galleryThumbnailSizeStorage = GalleryLayout.clampThumbnailSize(newValue) }
    }

    /// Asks the shared thumbnail pipeline for a gallery thumbnail, at the size the gallery asked
    /// for. The drawer's own path is separate only in *which view* it fills; the pipeline and its
    /// cache are the same actor, so a thumbnail decoded for one mode is a hit in the other.
    func requestGalleryThumbnail(for item: FolderItem, index: Int, maxPixelSize: Int,
                                 completion: @escaping (Int, CGImage?, GalleryThumbnailSkip) -> Void) {
        guard folderRequestsEnabled else { return }
        galleryThumbnailTasks[item.url.path]?.cancel()
        let requestID = UUID()
        galleryThumbnailRequestIDs[item.url.path] = requestID

        // The drawer's rule, applied to the grid: the picture on screen is resampled from the bitmap
        // the canvas already decoded rather than re-reading the whole compressed stream. That is what
        // makes the drawer's own current cell instant, and it is the only way a grid cell can be
        // filled at all for a file whose thumbnail would cost a whole-stream decode. The result is
        // remembered at this size, so the grid and the drawer are free from then on.
        //
        if case let .displayed(source) = loadState, source.url == item.url, source.isCurrent,
           let bitmap = viewerState.currentImage {
            let preview = Task { [weak self] in
                guard let self else { return }
                let image = await self.thumbnails.previewAndRemember(from: bitmap, for: item.url,
                                                                     maxPixelSize: maxPixelSize)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled, self.galleryThumbnailRequestIDs[item.url.path] == requestID else { return }
                    self.galleryThumbnailTasks[item.url.path] = nil
                    self.galleryThumbnailRequestIDs[item.url.path] = nil
                    completion(index, image, image == nil ? .failed : .none)
                }
            }
            galleryThumbnailTasks[item.url.path] = preview
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            // An oversized source costs the same whole-stream decode at *any* target size — measured
            // on a real 48,000 × 32,000 PNG: 18.4 s at 320 px, and the same at 64 px and with
            // `kCGImageSourceSubsampleFactor` 16 — so a grid of them would start one per visible cell
            // and spend minutes. The drawer already refuses to pay it; the grid now agrees, and the
            // thumbnail appears as soon as the file is opened, because then its pixels are in hand.
            if await self.probe.isOversized(item.url) {
                // The cascade's third leg, before the placeholder: macOS usually has a thumbnail for a
                // file the user has seen, and it costs 23 ms when it does.
                let system = await self.thumbnails.systemThumbnail(for: item.url,
                                                                   maxPixelSize: maxPixelSize)
                await MainActor.run {
                    guard !Task.isCancelled, self.galleryThumbnailRequestIDs[item.url.path] == requestID else { return }
                    self.galleryThumbnailTasks[item.url.path] = nil
                    self.galleryThumbnailRequestIDs[item.url.path] = nil
                    if let system {
                        completion(index, system, .none)
                    } else {
                        completion(index, nil, .oversized)
                    }
                }
                return
            }
            let image = try? await self.thumbnails.thumbnail(for: item.url,
                                                             maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, self.galleryThumbnailRequestIDs[item.url.path] == requestID else { return }
                self.galleryThumbnailTasks[item.url.path] = nil
                self.galleryThumbnailRequestIDs[item.url.path] = nil
                completion(index, image, image == nil ? .failed : .none)
            }
        }
        galleryThumbnailTasks[item.url.path] = task
    }

    func cancelGalleryThumbnails() {
        for task in galleryThumbnailTasks.values { task.cancel() }
        galleryThumbnailTasks.removeAll()
        galleryThumbnailRequestIDs.removeAll()
    }

    /// A folder was chosen in the tree: the gallery and the image viewer move to it together.
    ///
    /// This publishes a *directory*, so it cannot go through `open(url:)`, which takes a file and
    /// scans its parent. It scans the chosen folder, hands the session the new list, and — because
    /// the caller is the browser — leaves the mode alone.
    func openFolder(_ url: URL) {
        needsFinderOrder = false
        folderRequestsEnabled = true
        directlyOpenedFile = nil
        pendingDirectOpenURL = nil
        let directory = folderAccessStore.directoryForOpening(url)
        let changedFolder = session.directory != directory
        let generation = beginFolderRequest(directory)
        clearFolderReadFailure()
        if changedFolder && !session.items.isEmpty { session.setItems([], reason: .navigation) }
        Task { [weak self] in
            await self?.readFolder(directory, generation: generation, selection: .first)
        }
    }

    func directoryRequiringSelection(beforeReading url: URL) -> URL? {
        folderAccessStore.directoryRequiringSelection(beforeReading: url)
    }

    /// A gallery item was opened: back to the image mode, showing that item.
    func openGalleryItem(at index: Int) {
        session.select(index: index)
        leaveFolderBrowser()
    }
}

/// CADisplayLink retains its target; the closure holds the viewer weakly.
@MainActor
private final class AnimationRefreshTarget: NSObject {
    var tick: ((CADisplayLink) -> Void)?
    @objc func fire(_ link: CADisplayLink) { tick?(link) }
}
