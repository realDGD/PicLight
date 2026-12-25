import Foundation
import CoreGraphics

public enum PlaybackState: Equatable, Sendable {
    case staticImage
    case playing
    case paused
}

/// A path alone cannot distinguish an on-screen bitmap from a file saved over it.
struct ViewerSource: Equatable, Sendable {
    let url: URL
    let version: SourceFileIdentity

    init(_ url: URL) {
        self.url = url
        version = SourceFileIdentity.read(at: url)
    }

    var isCurrent: Bool { self == ViewerSource(url) }
}

/// Only a completed load (including an explicitly identified decode error) can
/// authorize an operation on the selected file in image mode.
enum ViewerLoadState: Equatable {
    case empty
    case loading(ViewerSource)
    case displayed(ViewerSource)
    case failed(ViewerSource)

    var resolved: ViewerSource? {
        switch self {
        case let .displayed(source), let .failed(source): return source
        case .empty, .loading: return nil
        }
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

/// Viewer-side state: what to draw, how it plays and which chrome is visible.
/// Window geometry (including native full screen) is deliberately not mirrored here.
@MainActor
public final class ViewerState {
    public var playback: PlaybackState = .staticImage
    public var frameIndex: Int = 0
    public var pageIndex: Int = 0
    public var isImmersive: Bool = false
    public var errorMessage: String?

    public private(set) var descriptor: ImageDescriptor?
    public private(set) var metadata: ImageMetadata?
    public private(set) var currentImage: CGImage?
    public var viewport = ViewportState()

    public var onImageChanged: (() -> Void)?
    public var onPlaybackChanged: (() -> Void)?

    public init() {}

    public var isAnimated: Bool { descriptor?.animated == true }
    public var isMultiPage: Bool { (descriptor?.pageCount ?? 1) > 1 }
    public var pageDescription: String? {
        guard isMultiPage, let descriptor else { return nil }
        return "\(pageIndex + 1) / \(descriptor.pageCount)"
    }

    /// - Parameter startsFitted: whether this head is a *new* picture rather than a new decode of the
    ///   one on screen. A resize changes the decode level and arrives as another head; re-fitting
    ///   there would undo the zoom the user chose. A new picture, on the other hand, always starts
    ///   fitted to the window.
    public func apply(head: DecodedImageHead, startsFitted: Bool = true, pageIndex: Int = 0) {
        descriptor = head.descriptor
        metadata = head.metadata
        currentImage = head.image
        frameIndex = 0
        self.pageIndex = pageIndex
        errorMessage = nil
        playback = head.descriptor.animated ? .playing : .staticImage
        // The zoom itself is applied by the view, which is what knows the canvas size: setting it here
        // from `viewport.fitScale` used the *previous* image's fit scale, which left a new picture
        // smaller than the window (or kept the old picture's zoom).
        viewport = ViewportState(fitScale: viewport.fitScale, zoomScale: viewport.fitScale,
                                 normalizedCenter: CGPoint(x: 0.5, y: 0.5))
        if startsFitted { wantsFitOnNextPublish = true }
        onImageChanged?()
        onPlaybackChanged?()
    }

    /// Whether the publisher should fit the new image to the canvas. Clears the request.
    public func consumeFitRequest() -> Bool {
        defer { wantsFitOnNextPublish = false }
        return wantsFitOnNextPublish
    }

    /// Set when a picture arrives that the user did not choose a zoom for. See `apply(head:startsFitted:)`.
    private var wantsFitOnNextPublish = false

    public func apply(frame: DecodedFrame) {
        currentImage = frame.image
        frameIndex = frame.index
        onImageChanged?()
    }

    /// A folder with no supported images is a normal state, not an error.
    public func applyEmptyState() {
        clearForNewImage()
        onImageChanged?()
        onPlaybackChanged?()
    }

    public func apply(error: String) {
        clearForNewImage()
        errorMessage = error
        onImageChanged?()
        onPlaybackChanged?()
    }

    /// Reset the logical image without publishing a blank canvas between selections.
    public func clearForNewImage() {
        playback = .staticImage
        frameIndex = 0
        pageIndex = 0
        currentImage = nil
        descriptor = nil
        metadata = nil
        errorMessage = nil
        wantsFitOnNextPublish = false
        viewport = ViewportState()
    }

    public func togglePlayback() {
        guard isAnimated else { return }
        playback = playback == .playing ? .paused : .playing
        onPlaybackChanged?()
    }

    public func pausePlayback() {
        guard playback == .playing else { return }
        playback = .paused
        onPlaybackChanged?()
    }

    public func resumePlayback() {
        guard isAnimated, playback == .paused else { return }
        playback = .playing
        onPlaybackChanged?()
    }

    /// Immersive toggling changes chrome policy only; window geometry is untouched.
    public func toggleImmersive() {
        isImmersive.toggle()
    }

    // MARK: - Viewport commands

    public func fitScaleFor(imagePixels: CGSize, viewPoints: CGSize) -> CGFloat {
        let size = ViewportState.displayedPixelSize(imagePixels, quarterTurns: viewport.normalizedQuarterTurns)
        return ViewportState.fitScale(imagePixels: size, viewPoints: viewPoints)
    }

    public func updateFitScale(imagePixels: CGSize, viewPoints: CGSize) {
        viewport.fitScale = fitScaleFor(imagePixels: imagePixels, viewPoints: viewPoints)
        viewport.clampCenter(imagePixels: imagePixels, viewPoints: viewPoints, backingScale: 1)
    }

    public func setZoomToFit(imagePixels: CGSize, viewPoints: CGSize) {
        updateFitScale(imagePixels: imagePixels, viewPoints: viewPoints)
        viewport.zoomScale = viewport.fitScale
        viewport.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
    }

    public func setZoomToFitWidth(imagePixels: CGSize, viewPoints: CGSize) {
        updateFitScale(imagePixels: imagePixels, viewPoints: viewPoints)
        let size = ViewportState.displayedPixelSize(imagePixels, quarterTurns: viewport.normalizedQuarterTurns)
        viewport.zoomScale = ViewportState.fitWidthScale(imagePixels: size, viewPoints: viewPoints)
        viewport.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
    }

    public func setZoomToActualPixels(backingScale: CGFloat) {
        viewport.zoomScale = ViewportState.actualPixelScale(backingScale: backingScale)
    }

    public func toggleFitAndDoubleFit(imagePixels: CGSize, viewPoints: CGSize) {
        let fit = fitScaleFor(imagePixels: imagePixels, viewPoints: viewPoints)
        if viewport.isAtFit {
            viewport.fitScale = fit
            viewport.zoomScale = ViewportState.doubleFitScale(fit: fit)
        } else {
            viewport.fitScale = fit
            viewport.zoomScale = fit
            viewport.normalizedCenter = CGPoint(x: 0.5, y: 0.5)
        }
    }
}
