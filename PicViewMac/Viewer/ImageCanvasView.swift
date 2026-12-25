import AppKit
import Metal

/// Layer-backed canvas that draws the current `RenderImage` with the viewport
/// transform. Color-space information travels with the image; nothing is
/// flattened to unmanaged device RGB.
///
/// Geometry comes from the render image's descriptor, never from the bitmap: a
/// bounded proxy is smaller than the source it represents, so `bitmap.width/height`
/// must not leak into Fit, pan clamping, rotation or the navigator.
public final class ImageCanvasView: NSView {
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public var renderImage: RenderImage? {
        didSet {
            guard renderImage != oldValue else { return }
            pushToMetal()
            needsDisplay = true
        }
    }

    /// The bitmap currently on screen. Read-only on purpose: pixels cannot be
    /// published without the geometry they belong to.
    public var image: CGImage? { renderImage?.bitmap }

    /// Already uploaded by the animation worker; drawing only binds this texture.
    var animationFrame: AnimationFrameLease? {
        didSet {
            if animationFrame?.texture != nil { metalRenderer?.discardProxyTexture() }
            pushToMetal(); needsDisplay = true
        }
    }
    var animationDevice: MTLDevice? { metalRenderer?.device }
    var animationPresentationSnapshot: AnimationPresentationMetrics.Snapshot? {
        metalSurface?.animationPresentationMetrics.snapshot
    }
    func discardAnimationPresentationInterval() { metalSurface?.animationPresentationMetrics.discardInterval() }
    func recordAnimationPoll(sequence: Int, at time: Double, available: Bool) {
        metalSurface?.animationPresentationMetrics.poll(sequence: sequence, at: time, available: available)
    }

    /// Native-detail tiles drawn over the bounded proxy. The proxy is always drawn
    /// first, so a missing or late tile degrades to exactly what was on screen before
    /// rather than to a hole.
    public var nativeTiles: [NativeTile] = [] {
        didSet {
            guard nativeTiles.map({ $0.key }) != oldValue.map({ $0.key }) else { return }
            // Tiles on screen are protected from the texture budget: a warm upload must never evict
            // what is being drawn.
            metalRenderer?.setProtectedTileKeys(Set(nativeTiles.map { $0.key }))
            pushToMetal()
            needsDisplay = true
        }
    }

    public var viewport = ViewportState() {
        didSet { pushToMetal(); needsDisplay = true; onViewportChange?(viewport) }
    }

    public var backgroundColor: NSColor = .clear {
        didSet { pushToMetal(); needsDisplay = true }
    }

    // MARK: - Metal

    /// Creates the renderer; injectable so a test can force the Quartz fallback.
    ///
    /// `PICLIGHT_DISABLE_METAL=1` forces the Quartz path at runtime. It exists for A/B
    /// measurement and support triage (the animation frame path is measured both ways
    /// in the large-image notes) and never changes behaviour unless set.
    var metalRendererFactory: () -> MetalImageRenderer? = {
        if ProcessInfo.processInfo.environment["PICLIGHT_DISABLE_METAL"] == "1" { return nil }
        return MetalImageRenderer()
    }
    private var metalSurface: MetalCanvasSurface?
    /// Kept so tile textures can be trimmed from the viewer's side; the surface holds the
    /// same renderer.
    private var metalRenderer: MetalImageRenderer?

    /// True when this canvas is drawing through Metal rather than Quartz.
    public var isUsingMetal: Bool { metalSurface != nil }

    /// True when the bitmap on screen can actually be presented by Metal. A 16-bit or
    /// indexed bitmap cannot, and then the Quartz path draws it — with the same
    /// source-rectangle geometry, never an oversized native decode.
    public var isUsingMetalForCurrentImage: Bool {
        guard metalSurface != nil, let renderImage else { return false }
        return animationFrame?.texture != nil || MetalImageRenderer.canRender(renderImage.bitmap)
    }

    /// Metal is set up only inside a real window, so headless tests and the drawing
    /// they assert keep exercising the Quartz path.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            metalSurface?.removeFromSuperview()
            metalSurface = nil
            metalRenderer = nil
            needsDisplay = true
            return
        }
        guard metalSurface == nil, let renderer = metalRendererFactory(),
              let surface = MetalCanvasSurface(frame: bounds, renderer: renderer) else {
            needsDisplay = true
            return
        }
        addSubview(surface)
        metalSurface = surface
        metalRenderer = renderer
        // A background upload that finishes for a tile the draw path missed has to repaint: nothing
        // else will ask again until the next user event, and the screen would keep showing the proxy
        // for a tile that is ready. The main-queue hop coalesces a burst of completions into frames.
        renderer.setTextureBecameReadyHandler { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.metalSurface != nil else { return }
                self.pushToMetal()
                self.needsDisplay = true
            }
        }
        pushToMetal()
        needsDisplay = true
    }

    private func pushToMetal() {
        guard let surface = metalSurface else { return }
        let renderable = animationFrame?.texture != nil || (renderImage.map { MetalImageRenderer.canRender($0.bitmap) } ?? false)
        surface.isHidden = !renderable
        let renderableTiles = renderable ? nativeTiles.filter { MetalImageRenderer.canRender($0.image) } : []
        surface.update(renderImage: renderable ? renderImage : nil,
                       nativeTiles: renderableTiles,
                       viewport: viewport, backgroundColor: backgroundColor, animationFrame: animationFrame)
    }

    public var wheelMode: WheelMode = .zoom { didSet { router.wheelMode = wheelMode } }
    /// Which way a wheel pans; `.automatic` decides per event. See `WheelPanDirection`.
    public var wheelPanDirection: WheelPanDirection = .automatic

    /// Whether this event came from a wheel rather than a trackpad.
    ///
    /// `hasPreciseScrollingDeltas` cannot answer it: a smooth-scrolling mouse sends continuous events
    /// exactly like a trackpad's, which is why a wheel kept feeling reversed after the first fix
    /// (reported: "滚轮现在还是反的"). What a trackpad always has and a wheel never has is a *gesture
    /// phase*: real two-finger scrolling arrives with `.began`/`.changed`/`.ended` and momentum, while a
    /// wheel's events carry no phase at all. The setting overrides the guess either way.
    nonisolated static func cameFromAWheel(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase,
                                           hasPreciseDeltas: Bool) -> Bool {
        if phase != [] || momentumPhase != [] { return false }
        return true
    }
    public var swipeMode: SwipeMode = .smart { didSet { router.swipeMode = swipeMode } }
    public var doubleClickMode: DoubleClickMode = .fitDoubleFit
    public var wheelZoomSensitivity: CGFloat = 0.0015 {
        didSet { router.wheelZoomSensitivity = wheelZoomSensitivity }
    }

    /// -1 previous, +1 next. The canvas never touches folder state itself.
    public var onNavigate: ((Int) -> Void)?
    public var onViewportChange: ((ViewportState) -> Void)?

    /// Reports a viewport change the user asked for, so the publisher can tell it apart from the
    /// fit the window performs on a new picture.
    func noteUserViewportChange() {
        onUserViewportChange?()
    }

    /// Fired when the *user* moves the viewport — a pinch, a wheel, a swipe, a drag, a zoom button —
    /// and never for the fit the window performs on a new picture. The publisher needs the
    /// difference: a picture that is still decoding may not throw away a zoom somebody asked for
    /// while they waited (measured: ~20 s of waiting for a 1.9 GB PNG).
    public var onUserViewportChange: (() -> Void)?
    public var onDoubleClickAction: (() -> Void)?
    public var onPointerActivity: (() -> Void)?
    public var onZoomChanged: (() -> Void)?
    /// Supplies the right-click menu. The canvas does not build it: the commands belong to the
    /// viewer, and a second copy of them here is exactly the duplication the spec forbids.
    public var contextMenuProvider: (() -> NSMenu?)?

    public var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    private var router = GestureRouter()
    private var isDragging = false

    public override var isFlipped: Bool { false }
    public override var acceptsFirstResponder: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Geometry helpers

    /// Logical source size of the image being shown. Zero when nothing is loaded.
    public var imagePixelSize: CGSize { renderImage?.sourcePixelSize ?? .zero }

    /// Fit uses the displayed axes. Pan, clamping and rendering take the original
    /// source size because they already apply the viewport transform internally.
    var displayedPixelSize: CGSize {
        ViewportState.displayedPixelSize(imagePixelSize, quarterTurns: viewport.normalizedQuarterTurns)
    }

    /// Recomputes the fit scale for the current geometry.
    ///
    /// Fit is *sticky*: a picture that was filling the window keeps filling it when the window (or the
    /// canvas) changes size — the window is resized to the image when a file opens, and without this
    /// the zoom stayed at the pre-resize fit and the picture sat with a margin all round. A zoom the
    /// user chose is left exactly as it is.
    public func refit() {
        guard renderImage != nil, bounds.width > 0, bounds.height > 0 else {
            GestureTrace.note("canvas.refit skipped (no image or no bounds)")
            return
        }
        GestureTrace.note("canvas.refit wasAtFit=\(viewport.isAtFit) before=\(viewport.zoomScale)")
        var updated = viewport
        let wasAtFit = viewport.isAtFit
        updated.fitScale = ViewportState.fitScale(imagePixels: displayedPixelSize, viewPoints: bounds.size)
        if wasAtFit { updated.zoomScale = updated.fitScale }
        updated.clampCenter(imagePixels: imagePixelSize, viewPoints: bounds.size, backingScale: backingScale)
        viewport = updated
    }

    /// Multiplies the zoom by `factor`, around the centre of the view.
    ///
    /// Goes through the same intent the wheel and pinch gestures produce, so the clamping rules
    /// (never below a quarter of Fit, never above the 40× ceiling) and the "zoom is around a point"
    /// behaviour are one implementation rather than a second one that can drift.
    public func zoomBy(factor: CGFloat) {
        noteUserViewportChange()
        guard renderImage != nil, factor > 0, factor.isFinite else { return }
        apply(.zoom(factor: factor, anchor: CGPoint(x: bounds.midX, y: bounds.midY)))
    }

    public func setZoomToFit() {
        guard renderImage != nil else { return }
        var updated = viewport
        updated.fitScale = ViewportState.fitScale(imagePixels: displayedPixelSize, viewPoints: bounds.size)
        updated.zoomScale = updated.fitScale
        updated.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
        viewport = updated
        onZoomChanged?()
    }

    public func setZoomToFitWidth() {
        guard renderImage != nil else { return }
        var updated = viewport
        updated.fitScale = ViewportState.fitScale(imagePixels: displayedPixelSize, viewPoints: bounds.size)
        updated.zoomScale = ViewportState.fitWidthScale(imagePixels: displayedPixelSize,
                                                       viewPoints: bounds.size)
        updated.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
        viewport = updated
        onZoomChanged?()
    }

    public func setZoomToActualPixels() {
        var updated = viewport
        updated.zoomScale = ViewportState.actualPixelScale(backingScale: backingScale)
        updated.clampCenter(imagePixels: imagePixelSize, viewPoints: bounds.size, backingScale: backingScale)
        viewport = updated
        onZoomChanged?()
    }

    public func toggleFitAndDoubleFit() {
        guard renderImage != nil else { return }
        var updated = viewport
        let fit = ViewportState.fitScale(imagePixels: displayedPixelSize, viewPoints: bounds.size)
        if updated.isAtFit {
            updated.fitScale = fit
            updated.zoomScale = ViewportState.doubleFitScale(fit: fit)
        } else {
            updated.fitScale = fit
            updated.zoomScale = fit
            updated.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
        }
        viewport = updated
        onZoomChanged?()
    }

    public func rotateClockwise() {
        rotate(toQuarterTurns: viewport.normalizedQuarterTurns + 1)
    }

    public func rotateCounterClockwise() {
        rotate(toQuarterTurns: viewport.normalizedQuarterTurns + 3)
    }

    /// Rotation and mirroring carry the image point under the view centre across the
    /// change. Reusing the same normalized pair would keep the *numbers* and move the
    /// user somewhere else entirely — the pair means different image points once the
    /// axes have turned.
    private func rotate(toQuarterTurns turns: Int) {
        guard imagePixelSize != .zero else { return }
        let source = imagePixelSize
        var updated = viewport
        let imagePoint = viewport.imagePointUnderViewCenter(sourcePixelSize: source)
        updated.viewRotationQuarterTurns = turns
        updated.normalizedCenter = ViewportState.normalizedCenter(
            keeping: imagePoint, sourcePixelSize: source,
            quarterTurns: updated.normalizedQuarterTurns,
            mirroredHorizontally: updated.mirroredHorizontally)
        updated.fitScale = ViewportState.fitScale(
            imagePixels: ViewportState.displayedPixelSize(source, quarterTurns: updated.normalizedQuarterTurns),
            viewPoints: bounds.size)
        if viewport.isAtFit { updated.zoomScale = updated.fitScale }
        updated.clampCenter(imagePixels: source, viewPoints: bounds.size, backingScale: backingScale)
        viewport = updated
    }

    public func toggleMirror() {
        guard imagePixelSize != .zero else { return }
        let source = imagePixelSize
        var updated = viewport
        let imagePoint = viewport.imagePointUnderViewCenter(sourcePixelSize: source)
        updated.toggleMirror()
        updated.normalizedCenter = ViewportState.normalizedCenter(
            keeping: imagePoint, sourcePixelSize: source,
            quarterTurns: updated.normalizedQuarterTurns,
            mirroredHorizontally: updated.mirroredHorizontally)
        updated.clampCenter(imagePixels: source, viewPoints: bounds.size, backingScale: backingScale)
        viewport = updated
    }

    private func canPan(deltaX: CGFloat) -> Bool {
        guard renderImage != nil else { return false }
        let rect = viewport.visibleNormalizedRect(imagePixels: imagePixelSize,
                                                  viewPoints: bounds.size)
        return deltaX > 0 ? rect.minX > 0.001 : rect.maxX < 0.999
    }

    // MARK: - Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        backgroundColor.setFill()
        bounds.fill()
        // When the surface is presenting this bitmap, the canvas paints only the
        // background. An unsupported bitmap (16-bit, indexed) falls through to the
        // Quartz path below instead of leaving an empty canvas.
        if isUsingMetalForCurrentImage { return }
        guard let renderImage else { return }

        // The bitmap is mapped over the source rectangle: a bounded proxy and a
        // native bitmap must produce identical geometry for the same source. The
        // transform is shared with the Metal path so a rotated view cannot mean two
        // different things.
        let source = renderImage.sourcePixelSize
        let zoom = viewport.zoomScale
        // Interpolation is about *backing* pixels, not points: at 100 % on a 2× display
        // zoomScale is 0.5 point per source pixel, so the old `zoom < 0.999` test called a
        // true 1:1 pixel view a minification and smoothed it — which is exactly the blur
        // the Retina case reported. Minify → smooth; 1:1 and above → leave the pixels alone.
        let physicalScale = zoom * backingScale

        context.saveGState()
        context.interpolationQuality = physicalScale < 0.999 ? .high : .none
        context.concatenate(viewport.imageToViewTransform(sourcePixelSize: source,
                                                         viewSize: bounds.size))
        context.draw(renderImage.bitmap, in: CGRect(x: -source.width / 2, y: -source.height / 2,
                                                    width: source.width, height: source.height))
        // Native detail over the proxy: the same transform, each tile in its own source
        // rectangle. Tiles overlap by their gutter, and the overlapping pixels are the
        // same pixels, so no seam shows and no blend is needed.
        for tile in nativeTiles where MetalImageRenderer.canRender(tile.image) {
            context.draw(tile.image, in: ViewportState.centredSourceRect(tile.sourceRect,
                                                                        sourcePixelSize: source))
        }
        context.restoreGState()
    }

    // MARK: - Interaction

    /// Where a scroll event came from. A trackpad gesture produces two phases: the
    /// fingers, then - after they lift - a momentum coast that macOS keeps sending.
    enum ScrollGestureOrigin: Equatable {
        case mouseWheel
        case trackpadFingers
        case trackpadMomentum
    }

    nonisolated static func gestureOrigin(preciseDeltas: Bool, phase: NSEvent.Phase,
                                          momentumPhase: NSEvent.Phase) -> ScrollGestureOrigin {
        guard preciseDeltas else { return .mouseWheel }
        return momentumPhase == [] ? .trackpadFingers : .trackpadMomentum
    }

    public override func scrollWheel(with event: NSEvent) {
        onPointerActivity?()
        GestureTrace.note("canvas.scrollWheel d=\(event.scrollingDeltaX),\(event.scrollingDeltaY) "
                          + "phase=\(event.phase.rawValue) precise=\(event.hasPreciseScrollingDeltas) "
                          + "momentum=\(event.momentumPhase.rawValue)")
        let point = convert(event.locationInWindow, from: nil)
        let deltaX = event.scrollingDeltaX
        let deltaY = event.scrollingDeltaY
        let isMomentum = !event.momentumPhase.isEmpty
        // Phase boundaries can have zero deltas or arrive on a different axis.
        // Phase-less wheels send one independent step per event.
        if !isMomentum && (event.phase.isEmpty || event.phase.contains(.began)) {
            router.beginGesture()
        }
        defer {
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) { router.endGesture() }
        }

        // A clearly horizontal gesture pans, or reaches the edge and switches; the
        // vertical axis keeps the configured wheel behaviour in every state, so
        // zooming does not turn into panning once the image is enlarged.
        if abs(deltaX) > abs(deltaY) * 1.5 {
            // A wheel's sideways axis is a pan, not a swipe. A swipe means "the next picture", which is
            // a trackpad gesture; a tilt wheel pushed sideways is asking to move the picture, and in pan
            // mode it must scroll like the vertical axis does instead of navigating away.
            if treatsAsAWheel(event), router.wheelMode == .pan {
                apply(router.routeWheel(deltaY: deltaY, deltaX: deltaX, anchor: point,
                                        modifierZoomOut: event.modifierFlags.contains(.option),
                                        isMouseWheel: true))
                return
            }
            let intent = router.routeSwipe(
                deltaX: deltaX, deltaY: deltaY, viewWidth: bounds.width,
                isZoomedIn: viewport.isZoomedIn,
                canPanInDirection: canPan(deltaX: deltaX),
                canSwitch: !isMomentum
            )
            apply(intent)
            return
        }

        if isMomentum && router.wheelMode == .navigate { return }
        let intent = router.routeWheel(
            deltaY: deltaY, deltaX: deltaX, anchor: point,
            modifierZoomOut: event.modifierFlags.contains(.option),
            isMouseWheel: treatsAsAWheel(event)
        )
        apply(intent)
    }

    /// The device question, with the user's answer taking precedence over the detection.
    nonisolated func treatsAsAWheel(_ event: NSEvent) -> Bool {
        switch wheelPanDirection {
        case .automatic:
            return Self.cameFromAWheel(phase: event.phase, momentumPhase: event.momentumPhase,
                                       hasPreciseDeltas: event.hasPreciseScrollingDeltas)
        case .document:
            return true
        case .followGesture:
            return false
        }
    }

    public override func magnify(with event: NSEvent) {
        onPointerActivity?()
        let point = convert(event.locationInWindow, from: nil)
        let before = viewport.zoomScale
        let intent = router.routePinch(magnification: event.magnification, anchor: point)
        apply(intent)
        GestureTrace.note("canvas.magnify magnification=\(event.magnification) at=(\(Int(point.x)),\(Int(point.y))) "
                          + "intent=\(intent) zoom \(before) -> \(viewport.zoomScale) fit=\(viewport.fitScale)")
    }

    private func apply(_ intent: GestureIntent) {
        switch intent {
        case .none:
            break
        case let .zoom(factor, anchor):
            noteUserViewportChange()
            var updated = viewport
            updated.zoom(to: updated.zoomScale * factor, around: anchor, viewPoints: bounds.size,
                         imagePixels: imagePixelSize,
                         minScale: min(viewport.fitScale, ViewportState.actualPixelScale(backingScale: backingScale)) * 0.25,
                         maxScale: max(viewport.fitScale * 40, 8))
            viewport = updated
            onZoomChanged?()
        case let .pan(delta):
            noteUserViewportChange()
            // Panning is not a zoom: reporting it as one made every drag re-evaluate the
            // whole-image decode level, which is the wrong job for a gesture that only
            // moves the viewport (spec §9.5 / the tile window owns pan).
            var updated = viewport
            updated.pan(byViewDelta: delta, imagePixels: imagePixelSize, viewPoints: bounds.size)
            viewport = updated
        case .previousImage:
            onNavigate?(-1)
        case .nextImage:
            onNavigate?(1)
        }
    }

    /// Right-click and control-click. `menu(for:)` is the hook AppKit itself uses, so the menu
    /// appears on control-click as well as on a right-click, and it appears at the point of the
    /// click with no extra event plumbing.
    public override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?() ?? super.menu(for: event)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onPointerActivity?()
        if event.clickCount == 2 {
            switch doubleClickMode {
            case .fitDoubleFit: toggleFitAndDoubleFit()
            case .actualPixels: setZoomToActualPixels()
            case .toggleImmersive: onDoubleClickAction?()
            case .none: break
            case .closeWindow, .toggleFullScreen, .folderBrowser: onDoubleClickAction?()
            }
            return
        }
        isDragging = viewport.isZoomedIn
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        noteUserViewportChange()
        var updated = viewport
        // Mouse deltas use y-down device space; the unflipped canvas pans in y-up view space.
        updated.pan(byViewDelta: CGSize(width: event.deltaX, height: -event.deltaY),
                    imagePixels: imagePixelSize, viewPoints: bounds.size)
        viewport = updated
    }

    public override func mouseUp(with event: NSEvent) {
        isDragging = false
    }

    /// True while the pointer is dragging the image or the window is being resized:
    /// the moment never to start a bounded decode for a new level (§9.5).
    public var isInteracting: Bool {
        isDragging || (window?.inLiveResize ?? false)
    }

    /// Called after the canvas geometry (bounds or backing scale) changes, for the
    /// resize-driven level decision. Deliberately not called for viewport changes:
    /// zoom and pan must stay free.
    public var onGeometryChange: (() -> Void)?

    /// Drops GPU textures for tiles the viewer no longer publishes, so texture memory
    /// follows the tile cache instead of growing on its own.
    public func trimTileTextures(keeping keys: Set<NativeTileKey>) {
        metalRenderer?.trimTileTextures(keeping: keys)
    }

    /// Uploads warm tiles on the renderer's background queue, so a pan onto them is a draw
    /// rather than a main-thread upload (measured: 204 tiles cost 88 ms synchronously). The
    /// variant is fixed per batch so nothing mutable is shared with the upload thread.
    public func warmTileTextures(_ tiles: [NativeTile]) {
        metalRenderer?.warmTilesInBackground(tiles, variant: tileVariant)
    }

    /// The tile texture flavour for the current magnification (mipmapped while tiles are
    /// minified). Setting it drops the other flavour, so the GPU cache cannot hold both.
    public func setTileMipmapsEnabled(_ enabled: Bool) {
        let variant: MetalImageRenderer.TileTextureVariant = enabled ? .mipmapped : .baseOnly
        guard variant != tileVariant else { return }
        tileVariant = variant
        metalRenderer?.tileVariantForEncoding = variant
        metalRenderer?.dropTileTextures(of: enabled ? .baseOnly : .mipmapped)
    }

    private var tileVariant: MetalImageRenderer.TileTextureVariant = .baseOnly

    /// The renderer, for tests that drive the draw path directly.
    var metalRendererForTesting: MetalImageRenderer? { metalRenderer }

    /// Texture cache diagnostics, for tests and the acceptance runner.
    public func tileTextureDiagnostics() -> MetalImageRenderer.TileTextureDiagnostics {
        guard let renderer = metalRenderer else { return MetalImageRenderer.TileTextureDiagnostics() }
        return renderer.tileTextureDiagnostics()
    }

    public override func layout() {
        super.layout()
        if let metalSurface, metalSurface.frame != bounds {
            metalSurface.frame = bounds
            pushToMetal()
        }
        refit()
        onGeometryChange?()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refit()
        onGeometryChange?()
    }
}
