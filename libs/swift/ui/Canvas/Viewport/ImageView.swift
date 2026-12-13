internal import AVFoundation
internal import CoreGraphics
internal import Desktop
internal import Effects
internal import Encoding
internal import Foundation
internal import Interface
public import Rendering
public import SwiftUI
internal import System

// --- [MODELS] --------------------------------------------------------------------------

public struct ThumbnailRequest: Equatable, Sendable {
    private enum Source: Equatable, Sendable {
        case encoded(ImageThumbnail, Stat?, index: Int?, range: DynamicRangeMode?)
        case raster(RasterRevision, region: CGRect?)
    }

    private let source: Source
    private let maximumPixelDimension: Int

    init(thumbnail: ImageThumbnail, maximumPixelDimension: Int, at index: Int? = nil, range: DynamicRangeMode? = nil) {
        source = .encoded(thumbnail, thumbnail.fileVersion, index: index, range: range)
        self.maximumPixelDimension = maximumPixelDimension
    }

    init(raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil) {
        source = .raster(raster, region: region)
        self.maximumPixelDimension = maximumPixelDimension
    }

    func image(scale: CGFloat) async throws(RenderingError) -> Image {
        let pixels: CGImage =
            switch source {
            case .encoded(let thumbnail, let version, let index, let range):
                switch (try await thumbnail.decode(maximumPixelDimension: maximumPixelDimension, at: index, range: range), thumbnail.fileVersion) {
                case (let decoded, version): decoded
                default: throw RenderingError(.cancelled)
                }
            case .raster(let revision, let region): try await revision.preview(maximumPixelDimension: maximumPixelDimension, in: region)
            }
        let dynamicRange: Image.DynamicRange? =
            switch source {
            case .encoded(_, _, _, let range?): range.isExtended ? .high : .standard
            default: pixels.contentHeadroom > 1 ? .high : nil
            }
        return Image(decorative: pixels, scale: scale).allowedDynamicRange(dynamicRange)
    }
}

private struct ImageFetchKey<Request: Equatable & Sendable>: Equatable, Sendable {
    let request: Request
    let scale: CGFloat?
}

private struct ImageFetchResponse<Request: Equatable & Sendable> {
    let key: ImageFetchKey<Request>
    let phase: AsyncImagePhase
    let lastImage: Image?
}

private enum ImageFetchScale {
    case unscaled
    case display(override: CGFloat?)
}

private struct ImageLayoutPolicy: Equatable {
    let aspectRatio: CGFloat
    let scaleRange: ClosedRange<CGFloat>
    let nearestSamplingMinimumZoom: CGFloat
    let pixelGridMinimumZoom: CGFloat
}

private struct ImageGeometry: Equatable {
    let policy: ImageLayoutPolicy
    let size: CGSize
    let displayScale: CGFloat
    let imageBounds: CGRect

    init(policy: ImageLayoutPolicy, size: CGSize, displayScale: CGFloat) {
        self.policy = policy
        self.size = size
        self.displayScale = displayScale
        let view = CGRect(origin: .zero, size: size)
        let fitted = size.isFinite && !view.isEmpty ? AVMakeRect(aspectRatio: CGSize(width: policy.aspectRatio, height: 1), insideRect: view).size : .zero
        imageBounds = CGRect(origin: .zero, size: fitted.isFinite ? fitted : .zero)
    }
}

private struct ImageLayoutInput: Equatable {
    let geometry: ImageGeometry
    let requestedScale: CGFloat?
    let viewportScale: CGFloat
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FetchedImage<Request: Equatable & Sendable, Failure: Error, Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @State private var response: ImageFetchResponse<Request>?
    @State private var operation: UUID?
    private let request: Request?
    private let retainsPreviousImage: Bool
    private let fetchScale: ImageFetchScale
    private let fetch: @Sendable (Request, CGFloat?) async throws(Failure) -> Image
    private let content: (AsyncImagePhase) -> Content

    public init(
        request: Request?, retainsPreviousImage: Bool = false, fetch: @escaping @Sendable (Request) async throws(Failure) -> Image, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) { self.init(request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .unscaled, fetch: { value, _ throws(Failure) in try await fetch(value) }, content: content) }

    private init(
        request: Request?, retainsPreviousImage: Bool, fetchScale: ImageFetchScale, fetch: @escaping @Sendable (Request, CGFloat?) async throws(Failure) -> Image,
        @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.request = request
        self.retainsPreviousImage = retainsPreviousImage
        self.fetchScale = fetchScale
        self.fetch = fetch
        self.content = content
    }

    public var body: some View {
        let scale: CGFloat? =
            switch fetchScale {
            case .unscaled: nil
            case .display(let override): override ?? (displayScale.isFinite && displayScale > 0 ? displayScale : 1)
            }
        let key = request.map { ImageFetchKey(request: $0, scale: scale) }
        let phase: AsyncImagePhase =
            switch (key, response) {
            case (let key?, let cached?) where key == cached.key: cached.phase
            case (.some, let cached?) where retainsPreviousImage: cached.lastImage.map(AsyncImagePhase.success) ?? .empty
            default: .empty
            }
        return content(phase).task(id: key) {
            switch (Task.isCancelled, key) {
            case (false, let requested?) where response?.key != requested || response?.phase.image == nil:
                let token = UUID()
                operation = token
                let result = await Result { () async throws(Failure) in try await fetch(requested.request, requested.scale) }
                let outcome: AsyncImagePhase =
                    switch result {
                    case .success(let image): .success(image)
                    case .failure(let error): .failure(error)
                    }
                switch (Task.isCancelled, operation == token) {
                case (false, true): response = ImageFetchResponse(key: requested, phase: outcome, lastImage: outcome.image ?? (retainsPreviousImage ? response?.lastImage : nil))
                default: break
                }
            case (false, nil):
                operation = nil
                response = nil
            default: break
            }
        }
    }
}

extension FetchedImage where Request == ThumbnailRequest, Failure == RenderingError {
    public init(
        thumbnail: ImageThumbnail, maximumPixelDimension: Int, at index: Int? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil, retainsPreviousImage: Bool = false,
        @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            ThumbnailRequest(thumbnail: thumbnail, maximumPixelDimension: maximumPixelDimension, at: index, range: range), scale: scale, retainsPreviousImage: retainsPreviousImage, content: content)
    }

    public init(
        raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, scale: CGFloat? = nil, retainsPreviousImage: Bool = false,
        @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) { self.init(ThumbnailRequest(raster: raster, maximumPixelDimension: maximumPixelDimension, region: region), scale: scale, retainsPreviousImage: retainsPreviousImage, content: content) }

    init(_ request: ThumbnailRequest?, scale: CGFloat?, retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content) {
        let validOverride = scale.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .display(override: validOverride),
            fetch: { requested, effectiveScale throws(RenderingError) in try await requested.image(scale: effectiveScale ?? 1) }, content: content)
    }
}

public struct ZoomableImage: View {
    private enum Source {
        case display(Image)
        case raster(RasterRevision, maximumPixelDimension: Int)
    }

    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @FocusState private var focused: Bool
    @Binding private var scale: CGFloat
    @State private var viewport: CanvasViewport
    @State private var appliedGeometry: ImageGeometry?
    private enum ZoomTarget {
        case fit
        case scale
    }

    @State private var zoom: (spring: LogZoomSpring, startedAt: TimeInterval, fits: ZoomTarget)?

    private let source: Source
    private let layoutPolicy: ImageLayoutPolicy
    private let pixelSize: CGSize?
    private let showsPixelGrid: Bool
    private let requestedPixelGrid: CanvasGridPolicy?
    private let shortcuts: CanvasZoomShortcuts
    private let requestedStepFactor: CGFloat?
    private let requestedDoubleClickScale: CGFloat?

    public init?(
        _ image: Image, aspectRatio: CGFloat, scale: Binding<CGFloat>, scaleRange: ClosedRange<CGFloat> = CanvasStyle.Image.standard.scaleRange,
        nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom, pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom, pixelSize: CGSize? = nil,
        stepFactor: CGFloat? = nil, doubleClickScale: CGFloat? = nil, showsPixelGrid: Bool = true, pixelGrid: CanvasGridPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init()
    ) {
        self.init(
            source: .display(image), aspectRatio: aspectRatio, scale: scale, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom,
            pixelSize: pixelSize, stepFactor: stepFactor, doubleClickScale: doubleClickScale, showsPixelGrid: showsPixelGrid, pixelGrid: pixelGrid, shortcuts: shortcuts)
    }

    public init?(
        _ raster: RasterRevision, scale: Binding<CGFloat>, maximumPreviewPixelDimension: Int = RasterCache.Configuration.standard.maxEditBakeDimension,
        scaleRange: ClosedRange<CGFloat> = CanvasStyle.Image.standard.scaleRange, nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom, stepFactor: CGFloat? = nil, doubleClickScale: CGFloat? = nil, showsPixelGrid: Bool = true,
        pixelGrid: CanvasGridPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init()
    ) {
        switch maximumPreviewPixelDimension {
        case 1...:
            self.init(
                source: .raster(raster, maximumPixelDimension: maximumPreviewPixelDimension), aspectRatio: raster.bounds.width / raster.bounds.height, scale: scale, scaleRange: scaleRange,
                nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom, pixelSize: raster.bounds.size, stepFactor: stepFactor,
                doubleClickScale: doubleClickScale, showsPixelGrid: showsPixelGrid, pixelGrid: pixelGrid, shortcuts: shortcuts)
        default: return nil
        }
    }

    private init?(
        source: Source, aspectRatio: CGFloat, scale: Binding<CGFloat>, scaleRange: ClosedRange<CGFloat>, nearestSamplingMinimumZoom: CGFloat, pixelGridMinimumZoom: CGFloat, pixelSize: CGSize?,
        stepFactor: CGFloat?, doubleClickScale: CGFloat?, showsPixelGrid: Bool, pixelGrid: CanvasGridPolicy?, shortcuts: CanvasZoomShortcuts
    ) {
        let initialScale = scale.wrappedValue.isFinite ? scale.wrappedValue : 1
        let initialViewport = CanvasViewport(
            scale: initialScale, followsFit: initialScale == 1, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom)
        let validStep = stepFactor.map { factor in factor.isFinite && factor > 1 } ?? true
        let validDoubleClick = doubleClickScale.map { factor in factor.isFinite && factor > 1 } ?? true
        switch initialViewport {
        case let initial? where aspectRatio.isFinite && aspectRatio > 0 && validStep && validDoubleClick:
            self.source = source
            layoutPolicy = ImageLayoutPolicy(aspectRatio: aspectRatio, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom)
            self.pixelSize = pixelSize.flatMap { pixels in pixels.width.isFinite && pixels.height.isFinite && pixels.width > 0 && pixels.height > 0 ? pixels : nil }
            self.showsPixelGrid = showsPixelGrid
            requestedPixelGrid = pixelGrid
            self.shortcuts = shortcuts
            requestedStepFactor = stepFactor
            requestedDoubleClickScale = doubleClickScale
            _scale = scale
            _viewport = State(initialValue: initial)
        default: return nil
        }
    }

    private var stepFactor: CGFloat { requestedStepFactor ?? canvasStyle.image.stepFactor }

    private var doubleClickScale: CGFloat { requestedDoubleClickScale ?? canvasStyle.image.doubleClickScale }

    private var pixelGrid: CanvasGridPolicy? { showsPixelGrid ? requestedPixelGrid ?? canvasStyle.image.pixelGrid : nil }

    private var fitsScale: CGFloat { min(viewport.scaleRange.upperBound, max(1, viewport.scaleRange.lowerBound)) }

    private var fit: CanvasFit { CanvasFit(maximumScale: fitsScale) }

    private var imageBounds: CGRect { appliedGeometry?.imageBounds ?? .zero }

    private var isZoomedIn: Bool { viewport.scale > fitsScale * canvasStyle.image.zoomedInTolerance }

    private var animates: Bool { motionPolicy == .system && !renderActivity.isPaused && isEnabled }

    public var body: some View {
        let geometry = ImageGeometry(policy: layoutPolicy, size: viewport.viewportSize, displayScale: viewport.backingScale)
        let input = ImageLayoutInput(geometry: geometry, requestedScale: scale.isFinite ? scale : nil, viewportScale: viewport.scale)
        let schedule: AnimationTimelineSchedule = .animation(minimumInterval: renderActivity.frameInterval, paused: zoom == nil || !animates)
        let canvas = TimelineView(schedule) { timeline in
            InfiniteCanvas(
                viewport: Binding(get: { viewport }, set: receiveCanvasViewport), contentBounds: imageBounds, fit: fit, rubberBand: .standard,
                onNavigation: {
                    focused = true
                    zoom = nil
                }, background: { _ in Color.clear }, content: imageContent
            ).onChange(of: timeline.date) { _, time in advanceZoom(at: time.timeIntervalSinceReferenceDate) }
        }
        let navigation = canvas.focusable(isEnabled).focused($focused).pointerStyle(isEnabled && !suppressesPointerHover ? (isZoomedIn ? .zoomOut : .zoomIn) : nil).onTapGesture(
            count: 2, coordinateSpace: .local
        ) { location in
            switch location {
            case let anchor where isEnabled && anchor.isFinite:
                focused = true
                animateZoom(to: isZoomedIn ? fitsScale : doubleClickScale, at: anchor, fits: isZoomedIn ? .fit : .scale)
            default: break
            }
        }
        let keyboard = navigation.commands(LocalizedStringResource("Image", bundle: .module)) {
            let actions = focused ? CanvasZoomAction.allCases.filter { shortcuts.window[$0] != nil } : []
            actions.map { action in
                let controls = action.controls
                return Command(controls.id, controls.title, systemImage: controls.symbol, shortcut: shortcuts.window[action], isEnabled: canPerform(action)) { perform(action) }
            }
        }.onKeyPress { event in
            let action = CanvasZoomAction.allCases.first { action in shortcuts.focused[action]?.contains { shortcut in shortcut.key == event.key && shortcut.modifiers == event.modifiers } == true }
            switch action {
            case let action? where canPerform(action):
                perform(action)
                return .handled
            default: return .ignored
            }
        }
        return keyboard.accessibilityValue(Text(Double(viewport.scale), format: .percent)).accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: perform(.zoomIn)
            case .decrement: perform(.zoomOut)
            @unknown default: break
            }
        }.accessibilityAction(named: Text("Zoom to Fit", bundle: .module)) { perform(.fit) }.onChange(of: input, initial: true, reconcile).onChange(of: animates) { _, animated in
            switch (isEnabled, animated, zoom.take()) {
            case (true, false, let active?): applyZoom(active.spring.targetScale, at: active.spring.anchor, fits: active.fits)
            case (true, true, let active?): zoom = active
            default: break
            }
        }.onDisappear { zoom = nil }
    }

    @ViewBuilder private func imageContent(_ active: CanvasViewport) -> some View {
        let pixelScale = pixelSize.map { size in active.scale * imageBounds.width / size.width } ?? active.scale
        let interpolation: Image.Interpolation = pixelScale * active.backingScale >= active.nearestSamplingMinimumZoom ? .none : .high
        switch source {
        case .display(let image): image.interpolation(interpolation).resizable().canvasPlacement(.bounds(imageBounds))
        case .raster(let revision, let maximum):
            let detail = rasterDetail(for: revision, maximum: maximum, viewport: active)
            FetchedImage(raster: revision, maximumPixelDimension: maximum, scale: 1) { base in
                FetchedImage(detail.map { ThumbnailRequest(raster: revision, maximumPixelDimension: maximum, region: $0.region) }, scale: 1) { detailPhase in
                    let image = detailPhase.image ?? base.image
                    let placement = detailPhase.image == nil ? imageBounds : detail?.placement ?? imageBounds
                    image?.interpolation(interpolation).resizable().frame(width: placement.width * active.scale, height: placement.height * active.scale).position(
                        x: (placement.midX - imageBounds.minX) * active.scale, y: (placement.midY - imageBounds.minY) * active.scale
                    ).frame(width: imageBounds.width * active.scale, height: imageBounds.height * active.scale).environment(\.layoutDirection, .leftToRight)
                }
            }.canvasPlacement(.bounds(imageBounds))
        }
        switch pixelScale {
        case active.pixelGridMinimumZoom... where pixelScale.isFinite:
            let pixels = CanvasViewport(scale: pixelScale, backingScale: active.backingScale, scaleRange: pixelScale...pixelScale, pixelGridMinimumZoom: active.pixelGridMinimumZoom)
            pixels.flatMap { viewport in pixelGrid.map { CanvasDotGrid(viewport: viewport, policy: $0).canvasPlacement(.bounds(imageBounds)) } }
        default: EmptyView()
        }
    }

    private func rasterDetail(for revision: RasterRevision, maximum: Int, viewport: CanvasViewport) -> (region: CGRect, placement: CGRect)? {
        let visible = viewport.bounds.applying(viewport.viewportToWorld).intersection(imageBounds)
        let source = revision.bounds
        let previewPixels = CGFloat(maximum)
        switch visible {
        case let bounds where !bounds.isEmpty && max(source.width, source.height) > previewPixels && max(imageBounds.width, imageBounds.height) * viewport.effectiveBackingScale > previewPixels:
            let xDensity = source.width / imageBounds.width
            let yDensity = source.height / imageBounds.height
            let grid = CGFloat(RasterSnapshot.tileDimension)
            let left = floor((bounds.minX - imageBounds.minX) * xDensity / grid) * grid
            let right = ceil((bounds.maxX - imageBounds.minX) * xDensity / grid) * grid
            let top = floor((bounds.minY - imageBounds.minY) * yDensity / grid) * grid
            let bottom = ceil((bounds.maxY - imageBounds.minY) * yDensity / grid) * grid
            let region = CGRect(x: source.minX + left, y: source.maxY - bottom, width: right - left, height: bottom - top).intersection(source)
            return switch region {
            case let region where !region.isEmpty && region != source:
                (
                    region,
                    CGRect(
                        x: imageBounds.minX + (region.minX - source.minX) / xDensity, y: imageBounds.minY + (source.maxY - region.maxY) / yDensity, width: region.width / xDensity,
                        height: region.height / yDensity)
                )
            default: nil
            }
        default: return nil
        }
    }

    private func reconcile(_ previous: ImageLayoutInput, _ next: ImageLayoutInput) {
        let externalRequest = next.requestedScale != previous.requestedScale && next.requestedScale != next.viewportScale
        let layoutChanged = appliedGeometry != next.geometry
        let configured = layoutChanged ? viewport(in: next.geometry, replacing: imageBounds) : viewport
        let request = externalRequest ? next.requestedScale : nil
        switch appliedGeometry == next.geometry && request == nil ? nil : next.geometry {
        case let updated?:
            appliedGeometry = updated
            zoom = nil
        case nil: break
        }
        let nextViewport = request.map { configured.transformed(to: $0, rotation: configured.rotation, anchoredAt: configured.center).constrained(to: next.geometry.imageBounds) } ?? configured
        switch viewport == nextViewport ? nil : nextViewport {
        case let updated?: viewport = updated
        case nil: break
        }
        switch scale == nextViewport.scale ? nil : nextViewport.scale {
        case let updated?: scale = updated
        case nil: break
        }
    }

    private func receiveCanvasViewport(_ proposed: CanvasViewport) {
        switch proposed {
        case let resized where resized.viewportSize != viewport.viewportSize || resized.backingScale != viewport.backingScale:
            let geometry = ImageGeometry(policy: layoutPolicy, size: resized.viewportSize, displayScale: resized.backingScale)
            let next = viewport(in: geometry, replacing: imageBounds)
            appliedGeometry = geometry
            viewport = next
            zoom = nil
        default: viewport = proposed
        }
    }

    private func viewport(in geometry: ImageGeometry, replacing oldBounds: CGRect) -> CanvasViewport {
        let policy = geometry.policy
        let nextBounds = geometry.imageBounds
        let oldCenter = viewport.center.applying(viewport.viewportToWorld)
        let configured =
            CanvasViewport(
                offset: viewport.offset, scale: viewport.scale, rotation: viewport.rotation, backingScale: geometry.displayScale, followsFit: viewport.followsFit, viewportSize: geometry.size,
                scaleRange: policy.scaleRange, nearestSamplingMinimumZoom: policy.nearestSamplingMinimumZoom, pixelGridMinimumZoom: policy.pixelGridMinimumZoom) ?? viewport
        let fit = CanvasFit(maximumScale: min(configured.scaleRange.upperBound, max(1, configured.scaleRange.lowerBound)))
        switch nextBounds {
        case let bounds where bounds.isEmpty: return configured
        case let bounds where configured.followsFit: return configured.fitted(to: bounds, in: configured.bounds, policy: fit) ?? configured
        case let bounds:
            let anchor = oldBounds.isEmpty ? CGPoint(x: bounds.midX, y: bounds.midY) : CGPoint(x: oldCenter.x * (bounds.width / oldBounds.width), y: oldCenter.y * (bounds.height / oldBounds.height))
            return (configured.placing(anchor, at: configured.center, scale: configured.scale, rotation: configured.rotation, followsFit: false) ?? configured).constrained(to: bounds)
        }
    }

    private func projected(_ action: CanvasZoomAction) -> CanvasViewport {
        action.applying(to: viewport, in: viewport.bounds, content: imageBounds, fit: fit, step: stepFactor).constrained(to: imageBounds)
    }

    private func canPerform(_ action: CanvasZoomAction) -> Bool { isEnabled && !imageBounds.isEmpty && projected(action) != viewport }

    private func perform(_ action: CanvasZoomAction) {
        let target = projected(action)
        switch action {
        case _ where !isEnabled || imageBounds.isEmpty || target == viewport: break
        case .zoomIn, .zoomOut: animateZoom(to: target.scale, at: viewport.center)
        case .fit: animateZoom(to: target.scale, at: viewport.center, fits: .fit)
        case .resetRotation:
            zoom = nil
            viewport = target
        }
    }

    private func animateZoom(to requested: CGFloat, at anchor: CGPoint, fits: ZoomTarget = .scale) {
        let target = min(viewport.scaleRange.upperBound, max(viewport.scaleRange.lowerBound, requested))
        switch animates ? LogZoomSpring(startScale: viewport.scale, targetScale: target, anchor: anchor, spring: theme.motion.snappy) : nil {
        case let spring? where spring.settlingDuration > 0: zoom = (spring, Date.timeIntervalSinceReferenceDate, fits)
        default:
            zoom = nil
            applyZoom(target, at: anchor, fits: fits)
        }
    }

    private func advanceZoom(at time: TimeInterval) {
        switch zoom {
        case let active?:
            let elapsed = max(0, time - active.startedAt)
            let settled = active.spring.isSettled(at: elapsed)
            applyZoom(active.spring.scale(at: elapsed), at: active.spring.anchor, fits: settled ? active.fits : .scale)
            zoom = settled ? nil : active
        case nil: break
        }
    }

    private func applyZoom(_ target: CGFloat, at anchor: CGPoint, fits: ZoomTarget = .scale) {
        let next =
            switch fits {
            case .fit: CanvasZoomAction.fit.applying(to: viewport, in: viewport.bounds, content: imageBounds, fit: fit, step: stepFactor)
            case .scale: viewport.transformed(to: target, rotation: viewport.rotation, anchoredAt: anchor)
            }
        viewport = next.constrained(to: imageBounds)
    }
}
