internal import AVFoundation
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ImageGeometry: Equatable {
    let pixelSize: CGSize?
    let style: CanvasStyle.Image
    let size: CGSize
    let displayScale: CGFloat
    let imageBounds: CGRect

    init(pixelSize: CGSize?, style: CanvasStyle.Image, size: CGSize, displayScale: CGFloat) {
        self.pixelSize = pixelSize
        self.style = style
        self.size = size
        self.displayScale = displayScale
        let view = CGRect(origin: .zero, size: size.isPositiveFinite ? size : .zero)
        let fitted = pixelSize.map { pixels in AVMakeRect(aspectRatio: pixels, insideRect: view).size } ?? view.size
        imageBounds = CGRect(origin: .zero, size: view.isEmpty || !fitted.isFinite ? .zero : fitted)
    }

    func configure(_ viewport: CanvasViewport) -> CanvasViewport {
        CanvasViewport(
            offset: viewport.offset, scale: viewport.scale, rotation: viewport.rotation, backingScale: displayScale, followsFit: viewport.followsFit, viewportSize: size, scaleRange: style.scaleRange,
            nearestSamplingMinimumZoom: style.nearestSamplingMinimumZoom, pixelGridMinimumZoom: style.pixelGridMinimumZoom) ?? viewport.resized(to: size, backingScale: displayScale)
    }
}

private struct ImageLayoutInput: Equatable {
    let geometry: ImageGeometry
    let requestedScale: CGFloat?
    let viewportScale: CGFloat
}

private struct RasterTile: Hashable {
    static let side = 2 * RasterSnapshot.tileDimension

    let region: CGRect
    let placement: CGRect

    static func covering(_ visible: CGRect, of source: CGRect, shownIn bounds: CGRect, pixelsPerPoint: CGFloat) -> [Self] {
        let density = CGSize(width: source.width / bounds.width, height: source.height / bounds.height)
        let reduction = exp2(max(0, floor(log2(density.width / pixelsPerPoint))))
        let side = CGFloat(Self.side) * reduction
        let shown = visible.intersection(bounds)
        func steps(_ lower: CGFloat, _ upper: CGFloat, _ density: CGFloat) -> Range<Int> {
            let first = Int(exactly: floor(lower * density / side)) ?? 0
            let last = Int(exactly: ceil(upper * density / side)) ?? 0
            return first..<max(first, last)
        }
        let columns = steps(shown.minX - bounds.minX, shown.maxX - bounds.minX, density.width)
        let rows = steps(shown.minY - bounds.minY, shown.maxY - bounds.minY, density.height)
        return shown.isEmpty || !side.isFinite
            ? []
            : rows.flatMap { row in
                columns.compactMap { column in
                    let top = source.maxY - CGFloat(row) * side
                    let cell = CGRect(x: source.minX + CGFloat(column) * side, y: top - side - reduction, width: side + reduction, height: side + reduction)
                    let region = cell.intersection(source)
                    let origin = CGPoint(x: bounds.minX + (region.minX - source.minX) / density.width, y: bounds.minY + (source.maxY - region.maxY) / density.height)
                    let size = CGSize(width: region.width / density.width, height: region.height / density.height)
                    return region.isEmpty ? nil : Self(region: region, placement: CGRect(origin: origin, size: size))
                }
            }
    }
}

private struct TiledRaster: View {
    let revision: RasterRevision
    let previewDimension: Int
    let tiles: [RasterTile]
    let bounds: CGRect
    let scale: CGFloat
    let interpolation: Image.Interpolation
    @State private var ready: Set<RasterTile> = []

    var body: some View {
        let isCovered = !tiles.isEmpty && ready.isSuperset(of: tiles)
        ZStack {
            FetchedImage(ThumbnailRequest(raster: revision, maximumPixelDimension: previewDimension), scale: 1, retainsPreviousImage: true) { (phase: FetchedImagePhase<RenderingError>) in
                phase.image?.interpolation(interpolation).resizable()
            }.opacity(isCovered ? 0 : 1)
            ForEach(tiles, id: \.self) { tile in
                let frame = tile.placement
                FetchedImage(ThumbnailRequest(raster: revision, maximumPixelDimension: RasterTile.side + 1, region: tile.region), scale: 1) { (phase: FetchedImagePhase<RenderingError>) in
                    phase.image?.interpolation(interpolation).resizable().onAppear { ready.insert(tile) }.onDisappear { ready.remove(tile) }
                }.frame(width: frame.width * scale, height: frame.height * scale).position(x: (frame.midX - bounds.minX) * scale, y: (frame.midY - bounds.minY) * scale)
            }
        }.frame(width: bounds.width * scale, height: bounds.height * scale).environment(\.layoutDirection, .leftToRight)
    }
}

public struct ZoomableImage: View {
    private enum Source {
        case display(Image)
        case raster(RasterRevision)
    }

    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Binding private var scale: CGFloat
    @State private var viewport: CanvasViewport
    @State private var appliedGeometry: ImageGeometry?

    private let source: Source
    private let pixelSize: CGSize?
    private let interactions: ImageInteractions?
    private let shortcuts: CanvasZoomShortcuts

    public init(_ image: Image, size: CGSize, scale: Binding<CGFloat>, shortcuts: CanvasZoomShortcuts = .init()) {
        self.init(source: .display(image), pixelSize: size, scale: scale, interactions: nil, shortcuts: shortcuts)
    }

    public init(_ raster: RasterRevision, scale: Binding<CGFloat>, interactions: ImageInteractions? = nil, shortcuts: CanvasZoomShortcuts = .init()) {
        self.init(source: .raster(raster), pixelSize: raster.bounds.size, scale: scale, interactions: interactions, shortcuts: shortcuts)
    }

    private init(source: Source, pixelSize: CGSize, scale: Binding<CGFloat>, interactions: ImageInteractions?, shortcuts: CanvasZoomShortcuts) {
        self.source = source
        self.pixelSize = pixelSize.isPositiveFinite ? pixelSize : nil
        self.interactions = interactions
        self.shortcuts = shortcuts
        _scale = scale
        let initial = scale.wrappedValue.isFinite ? scale.wrappedValue : 1
        _viewport = State(initialValue: CanvasViewport(scale: initial, followsFit: initial == 1) ?? CanvasViewport())
    }

    private var fit: CanvasFit { CanvasFit(maximumScale: min(viewport.scaleRange.upperBound, max(1, viewport.scaleRange.lowerBound))) }

    private var imageBounds: CGRect { appliedGeometry?.imageBounds ?? .zero }

    private var isZoomedIn: Bool { viewport.scale > fit.maximumScale * canvasStyle.smartZoomTolerance }

    // --- [PRESENTATION]

    public var body: some View {
        let geometry = ImageGeometry(pixelSize: pixelSize, style: canvasStyle.image, size: viewport.viewportSize, displayScale: viewport.backingScale)
        let input = ImageLayoutInput(geometry: geometry, requestedScale: scale.isFinite ? scale : nil, viewportScale: viewport.scale)
        InfiniteCanvas(
            viewport: Binding(get: { viewport }, set: receiveCanvasViewport), contentBounds: imageBounds, fit: fit, rubberBand: .standard, shortcuts: shortcuts, content: imageContent,
            background: { _ in Color.clear }
        ).pointerStyle(isEnabled && !suppressesPointerHover ? (isZoomedIn ? .zoomOut : .zoomIn) : nil).onTapGesture(count: 2, coordinateSpace: .local) { location in
            let target = viewport.magnifying(at: location, onto: nil, content: imageBounds, fit: fit, style: canvasStyle).constrained(to: imageBounds)
            viewport = isEnabled && location.isFinite ? viewport.flying(to: target) : viewport
        }.environment(\.canvasStyle.zoomStepFactor, canvasStyle.image.stepFactor).onChange(of: input, initial: true, reconcile)
    }

    @ContentBuilder private func imageContent(_ region: CanvasRegion) -> some View {
        let style = canvasStyle.image
        let pixelScale = pixelSize.map { size in region.scale * imageBounds.width / size.width } ?? region.scale
        let interpolation: Image.Interpolation = pixelScale * region.backingScale >= viewport.nearestSamplingMinimumZoom ? .none : .high
        switch source {
        case .display(let image): image.interpolation(interpolation).resizable().aspectRatio(contentMode: .fit).canvasPlacement(.bounds(imageBounds))
        case .raster(let revision):
            let limit = max(1, style.maximumPreviewPixelDimension)
            let preview = ImagePixelBucket.resolve(endpointSize: imageBounds.size, displayScale: region.backingScale, naturalPixelSize: revision.bounds.size, maximumAllowedDimension: limit)
            let extent = max(imageBounds.width, imageBounds.height) * region.effectiveBackingScale
            let needsDetail = viewport.heading == nil && min(extent, max(revision.bounds.width, revision.bounds.height)) > CGFloat(preview.maximumPixelDimension)
            let tiles = needsDetail ? RasterTile.covering(region.world, of: revision.bounds, shownIn: imageBounds, pixelsPerPoint: region.effectiveBackingScale) : []
            let analyzed = ThumbnailRequest(raster: revision, maximumPixelDimension: limit)
            TiledRaster(revision: revision, previewDimension: preview.maximumPixelDimension, tiles: tiles, bounds: imageBounds, scale: region.scale, interpolation: interpolation).imageInteractions(
                region.rotation == .zero ? interactions : nil, in: analyzed
            ).canvasPlacement(.bounds(imageBounds))
        }
        switch (style.pixelGrid, pixelScale) {
        case (let grid?, viewport.pixelGridMinimumZoom...) where pixelScale.isFinite:
            CanvasViewport(scale: pixelScale, backingScale: region.backingScale, scaleRange: pixelScale...pixelScale, pixelGridMinimumZoom: viewport.pixelGridMinimumZoom).map { pixels in
                CanvasDotGrid(viewport: pixels).environment(\.canvasStyle.grid, grid).canvasPlacement(.bounds(imageBounds))
            }
        default: EmptyView()
        }
    }

    // --- [LAYOUT]

    private func reconcile(_ previous: ImageLayoutInput, _ next: ImageLayoutInput) {
        let externalRequest = next.requestedScale != previous.requestedScale && next.requestedScale != next.viewportScale
        let layoutChanged = appliedGeometry != next.geometry
        let configured = layoutChanged ? viewport(in: next.geometry, replacing: imageBounds) : viewport
        let request = externalRequest ? next.requestedScale : nil
        appliedGeometry = next.geometry
        let nextViewport = request.map { configured.transformed(to: $0, anchoredAt: configured.center).constrained(to: next.geometry.imageBounds) } ?? configured
        (viewport == nextViewport ? nil : $viewport)?.wrappedValue = nextViewport
        (scale == nextViewport.scale ? nil : $scale)?.wrappedValue = nextViewport.scale
    }

    private func receiveCanvasViewport(_ proposed: CanvasViewport) {
        switch proposed {
        case let resized where resized.viewportSize != viewport.viewportSize || resized.backingScale != viewport.backingScale:
            let geometry = ImageGeometry(pixelSize: pixelSize, style: canvasStyle.image, size: resized.viewportSize, displayScale: resized.backingScale)
            let next = viewport(in: geometry, replacing: imageBounds)
            appliedGeometry = geometry
            viewport = next
        default: viewport = proposed
        }
    }

    private func viewport(in geometry: ImageGeometry, replacing oldBounds: CGRect) -> CanvasViewport {
        let nextBounds = geometry.imageBounds
        let oldCenter = viewport.center.applying(viewport.viewportToWorld)
        let configured = geometry.configure(viewport)
        let fit = CanvasFit(maximumScale: min(configured.scaleRange.upperBound, max(1, configured.scaleRange.lowerBound)))
        switch nextBounds {
        case let bounds where bounds.isEmpty: return configured
        case let bounds where configured.followsFit: return configured.fitted(to: bounds, policy: fit) ?? configured
        case let bounds:
            let anchor = oldBounds.isEmpty ? CGPoint(x: bounds.midX, y: bounds.midY) : CGPoint(x: oldCenter.x * (bounds.width / oldBounds.width), y: oldCenter.y * (bounds.height / oldBounds.height))
            return (configured.placing(anchor, at: configured.center, scale: configured.scale, rotation: configured.rotation, followsFit: false) ?? configured).constrained(to: bounds)
        }
    }
}
