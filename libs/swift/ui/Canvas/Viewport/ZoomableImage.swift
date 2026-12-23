internal import AVFoundation
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

public struct ZoomableImage: View {
    public enum PixelGrid: Equatable, Sendable {
        case automatic
        case hidden
        case custom(CanvasGridPolicy)
    }

    private enum Source {
        case display(Image)
        case raster(RasterRevision, maximumPixelDimension: Int)
    }

    private enum ZoomTarget {
        case fit
        case scale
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
    @State private var zoom: (spring: LogZoomSpring, startedAt: TimeInterval, fits: ZoomTarget)?

    private let source: Source
    private let layoutPolicy: ImageLayoutPolicy
    private let pixelSize: CGSize?
    private let pixelGrid: PixelGrid
    private let shortcuts: CanvasZoomShortcuts
    private let requestedStepFactor: CGFloat?
    private let requestedDoubleClickScale: CGFloat?

    public init?(
        _ image: Image, aspectRatio: CGFloat, scale: Binding<CGFloat>, scaleRange: ClosedRange<CGFloat> = CanvasStyle.Image.standard.scaleRange,
        nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom, pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom, pixelSize: CGSize? = nil,
        stepFactor: CGFloat? = nil, doubleClickScale: CGFloat? = nil, pixelGrid: PixelGrid = .automatic, shortcuts: CanvasZoomShortcuts = .init()
    ) {
        self.init(
            source: .display(image), aspectRatio: aspectRatio, scale: scale, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom,
            pixelSize: pixelSize, stepFactor: stepFactor, doubleClickScale: doubleClickScale, pixelGrid: pixelGrid, shortcuts: shortcuts)
    }

    public init?(
        _ raster: RasterRevision, scale: Binding<CGFloat>, maximumPreviewPixelDimension: Int = RasterCache.Configuration.standard.maxEditBakeDimension,
        scaleRange: ClosedRange<CGFloat> = CanvasStyle.Image.standard.scaleRange, nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom, stepFactor: CGFloat? = nil, doubleClickScale: CGFloat? = nil, pixelGrid: PixelGrid = .automatic,
        shortcuts: CanvasZoomShortcuts = .init()
    ) {
        switch maximumPreviewPixelDimension {
        case 1...:
            self.init(
                source: .raster(raster, maximumPixelDimension: maximumPreviewPixelDimension), aspectRatio: raster.bounds.width / raster.bounds.height, scale: scale, scaleRange: scaleRange,
                nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom, pixelSize: raster.bounds.size, stepFactor: stepFactor,
                doubleClickScale: doubleClickScale, pixelGrid: pixelGrid, shortcuts: shortcuts)
        default: return nil
        }
    }

    private init?(
        source: Source, aspectRatio: CGFloat, scale: Binding<CGFloat>, scaleRange: ClosedRange<CGFloat>, nearestSamplingMinimumZoom: CGFloat, pixelGridMinimumZoom: CGFloat, pixelSize: CGSize?,
        stepFactor: CGFloat?, doubleClickScale: CGFloat?, pixelGrid: PixelGrid, shortcuts: CanvasZoomShortcuts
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
            self.pixelSize = pixelSize.flatMap { $0.isPositiveFinite ? $0 : nil }
            self.pixelGrid = pixelGrid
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

    private var pixelGridPolicy: CanvasGridPolicy? {
        switch pixelGrid {
        case .automatic: canvasStyle.image.pixelGrid
        case .hidden: nil
        case .custom(let policy): policy
        }
    }

    private var fitsScale: CGFloat { min(viewport.scaleRange.upperBound, max(1, viewport.scaleRange.lowerBound)) }

    private var fit: CanvasFit { CanvasFit(maximumScale: fitsScale) }

    private var imageBounds: CGRect { appliedGeometry?.imageBounds ?? .zero }

    private var isZoomedIn: Bool { viewport.scale > fitsScale * canvasStyle.image.zoomedInTolerance }

    private var animates: Bool { motionPolicy == .system && !renderActivity.isPaused && isEnabled }

    // --- [PRESENTATION]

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
            ).onChange(of: timeline.date) { _, _ in advanceZoom(at: CACurrentMediaTime()) }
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
            switch shortcuts.action(for: event) {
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
            let baseBucket = ImagePixelBucket.resolve(
                endpointSize: imageBounds.size, displayScale: active.backingScale, naturalPixelSize: revision.bounds.size, maximumAllowedDimension: maximum, quality: .standard)
            let detail = zoom == nil ? rasterDetail(for: revision, maximum: maximum, viewport: active) : nil
            FetchedImage(raster: revision, maximumPixelDimension: baseBucket.maximumPixelDimension, scale: 1, retainsPreviousImage: true) { base in
                let request = detail.map { ThumbnailRequest(raster: revision, maximumPixelDimension: maximum, region: $0.region) }
                FetchedImage(request, scale: 1, retainsPreviousImage: true) { (detailPhase: FetchedImagePhase<RenderingError>) in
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
            pixels.flatMap { viewport in pixelGridPolicy.map { CanvasDotGrid(viewport: viewport, policy: $0).canvasPlacement(.bounds(imageBounds)) } }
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

    // --- [LAYOUT]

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
        let nextViewport = request.map { configured.transformed(to: $0, anchoredAt: configured.center).constrained(to: next.geometry.imageBounds) } ?? configured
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
        case let bounds where configured.followsFit: return configured.fitted(to: bounds, policy: fit) ?? configured
        case let bounds:
            let anchor = oldBounds.isEmpty ? CGPoint(x: bounds.midX, y: bounds.midY) : CGPoint(x: oldCenter.x * (bounds.width / oldBounds.width), y: oldCenter.y * (bounds.height / oldBounds.height))
            return (configured.placing(anchor, at: configured.center, scale: configured.scale, rotation: configured.rotation, followsFit: false) ?? configured).constrained(to: bounds)
        }
    }

    // --- [ZOOMING]

    private func projected(_ action: CanvasZoomAction) -> CanvasViewport {
        let destination = zoom.map { active in viewport.transformed(to: active.spring.targetScale, anchoredAt: active.spring.anchor).constrained(to: imageBounds) } ?? viewport
        return action.applying(to: destination, content: imageBounds, fit: fit, step: stepFactor)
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
        let now = CACurrentMediaTime()
        let inheritedVelocity: Double =
            switch zoom {
            case let active?: active.spring.logVelocity(at: max(0, now - active.startedAt))
            case nil: 0
            }
        let target = min(viewport.scaleRange.upperBound, max(viewport.scaleRange.lowerBound, requested))
        switch animates ? LogZoomSpring(startScale: viewport.scale, targetScale: target, anchor: anchor, initialLogVelocity: inheritedVelocity, spring: theme.motion.snappy) : nil {
        case let spring? where spring.settlingDuration > 0: zoom = (spring, now, fits)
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
        viewport =
            switch fits {
            case .fit: projected(.fit)
            case .scale: viewport.transformed(to: target, anchoredAt: anchor).constrained(to: imageBounds)
            }
    }
}
