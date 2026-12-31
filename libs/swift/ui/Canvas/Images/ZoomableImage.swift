internal import AVFoundation
internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Imaging
internal import Interface
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ZoomableImage: View {
    private enum Source {
        case display(Image, CGSize)
        case raster(RasterRevision, ImageInteractions?)

        var pixelSize: CGSize? {
            let size =
                switch self {
                case .display(_, let size): size
                case .raster(let revision, _): revision.bounds.size
                }
            return size.isPositiveFinite ? size : nil
        }
    }

    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover

    @Binding private var scale: CGFloat

    @State private var viewport: CanvasViewport
    @State private var appliedGeometry: ImageGeometry?

    private let source: Source
    private let shortcuts: CanvasZoomShortcuts

    public init(_ image: Image, size: CGSize, scale: Binding<CGFloat>, shortcuts: CanvasZoomShortcuts = .init()) { self.init(source: .display(image, size), scale: scale, shortcuts: shortcuts) }

    public init(_ raster: RasterRevision, scale: Binding<CGFloat>, interactions: ImageInteractions? = nil, shortcuts: CanvasZoomShortcuts = .init()) {
        self.init(source: .raster(raster, interactions), scale: scale, shortcuts: shortcuts)
    }

    private init(source: Source, scale: Binding<CGFloat>, shortcuts: CanvasZoomShortcuts) {
        self.source = source
        self.shortcuts = shortcuts
        _scale = scale
        let initial = scale.wrappedValue.isFinite ? scale.wrappedValue : 1
        _viewport = State(initialValue: CanvasViewport(scale: initial, followsFit: initial == 1) ?? CanvasViewport())
    }

    private var imageBounds: CGRect { appliedGeometry?.imageBounds ?? .zero }

    // --- [PRESENTATION]

    public var body: some View {
        let geometry = geometry(of: viewport)
        let input = ImageLayoutInput(geometry: geometry, requestedScale: scale.isFinite ? scale : nil, viewportScale: viewport.scale)
        let extent = CanvasExtent(content: imageBounds, fit: geometry.fit, rubberBand: .standard)
        let isClose = viewport.scale > geometry.fit.maximumScale * canvasStyle.smartZoomTolerance
        InfiniteCanvas(
            viewport: Binding(get: { viewport }, set: receiveCanvasViewport), within: extent, shortcuts: shortcuts, content: imageContent,
            background: { _ in
                Color.clear.contentShape(Rectangle()).onTapGesture(count: 2, coordinateSpace: .canvasViewport, inputKinds: [.pointer, .directTouch]) { location in
                    let target = viewport.settled.magnifying(at: location, onto: nil, within: extent, style: canvasStyle)
                    $viewport.commit(isEnabled && location.isFinite ? viewport.flying(to: target) : viewport)
                }.pointerStyle(isEnabled && !suppressesPointerHover ? (isClose ? .zoomOut : .zoomIn) : nil)
            }
        ).environment(\.canvasStyle.zoomStepFactor, canvasStyle.image.stepFactor).onChange(of: input, initial: true, reconcile)
    }

    @ContentBuilder private func imageContent(_ region: CanvasRegion) -> some View {
        let style = canvasStyle.image
        let pixelScale = source.pixelSize.map { size in region.scale * imageBounds.width / size.width } ?? region.scale
        let interpolation: Image.Interpolation = pixelScale * region.backingScale >= style.nearestSamplingMinimumZoom ? .none : .high
        let grid = style.pixelGrid.flatMap { grid in grid.showsUnits(at: pixelScale) ? grid : nil }
        let pixels = CanvasViewport(scale: pixelScale, backingScale: region.backingScale, scaleRange: pixelScale...pixelScale)
        switch source {
        case .display(let image, _): image.interpolation(interpolation).resizable().scaledToFit().allowsHitTesting(false).canvasPlacement(.bounds(imageBounds))
        case .raster(let revision, let interactions):
            let limit = max(1, style.maximumPreviewPixelDimension)
            let preview = ImagePixelBucket.resolve(endpointSize: imageBounds.size, displayScale: region.backingScale, naturalPixelSize: revision.bounds.size, maximumAllowedDimension: limit)
            let extent = max(imageBounds.width, imageBounds.height) * region.effectiveBackingScale
            let needsDetail = min(extent, max(revision.bounds.width, revision.bounds.height)) > CGFloat(preview.maximumPixelDimension)
            let tiles = needsDetail ? RasterTile.covering(region.world, of: revision, shownIn: imageBounds, pixelsPerPoint: region.effectiveBackingScale) : []
            TiledRaster(revision: revision, previewDimension: preview.maximumPixelDimension, tiles: tiles, bounds: imageBounds, scale: region.scale, interpolation: interpolation).allowsHitTesting(
                false
            ).imageInteractions(interactions, in: ThumbnailRequest(raster: revision, maximumPixelDimension: limit)).canvasPlacement(.bounds(imageBounds))
        }
        grid.flatMap { grid in pixels.map { pixels in CanvasGrid(viewport: pixels, grid: grid).canvasPlacement(.bounds(imageBounds)) } }
    }

    // --- [LAYOUT]

    private func geometry(of viewport: CanvasViewport) -> ImageGeometry {
        ImageGeometry(pixelSize: source.pixelSize, style: canvasStyle.image, size: viewport.viewportSize, displayScale: viewport.backingScale)
    }

    private func reconcile(_ previous: ImageLayoutInput, _ next: ImageLayoutInput) {
        let requested = next.requestedScale == previous.requestedScale || next.requestedScale == next.viewportScale ? nil : next.requestedScale
        let configured = appliedGeometry == next.geometry ? viewport : next.geometry.placing(viewport, from: imageBounds)
        let placed = requested.map { configured.settled.transformed(to: $0, anchoredAt: configured.center).constrained(to: next.geometry.imageBounds) } ?? configured
        appliedGeometry = next.geometry
        $viewport.commit(placed)
        $scale.commit(placed.scale)
    }

    private func receiveCanvasViewport(_ proposed: CanvasViewport) {
        let isResized = proposed.viewportSize != viewport.viewportSize || proposed.backingScale != viewport.backingScale
        let geometry = geometry(of: proposed)
        viewport = isResized ? geometry.placing(viewport, from: imageBounds) : proposed
        appliedGeometry = isResized ? geometry : appliedGeometry
    }
}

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

    var fit: CanvasFit { CanvasFit(maximumScale: CGFloat(1)[within: style.scaleRange]) }

    func placing(_ viewport: CanvasViewport, from previous: CGRect) -> CanvasViewport {
        func placed(_ position: CanvasViewport) -> CanvasViewport {
            let configured =
                CanvasViewport(
                    offset: position.offset, scale: position.scale, rotation: position.rotation, backingScale: displayScale, followsFit: position.followsFit, viewportSize: size,
                    scaleRange: style.scaleRange) ?? position.resized(to: size, backingScale: displayScale)
            let center = position.center.applying(position.viewportToWorld)
            let share = previous.isEmpty ? CGPoint(x: 0.5, y: 0.5) : CGPoint(x: (center.x - previous.minX) / previous.width, y: (center.y - previous.minY) / previous.height)
            let anchor = CGPoint(x: imageBounds.minX + share.x * imageBounds.width, y: imageBounds.minY + share.y * imageBounds.height)
            let isMoved = !imageBounds.isEmpty && (previous != imageBounds || position.viewportSize != size || position.scale != configured.scale)
            let framed = position.followsFit ? configured.fitted(to: imageBounds, policy: fit) : configured.centering(on: anchor).constrained(to: imageBounds)
            return isMoved ? framed ?? configured : configured
        }
        let settled = placed(viewport.settled)
        return viewport.destination.map { settled.flying(to: placed($0)) } ?? settled
    }
}

private struct ImageLayoutInput: Equatable {
    let geometry: ImageGeometry
    let requestedScale: CGFloat?
    let viewportScale: CGFloat
}

private struct RasterTile: Identifiable {
    private static let side = 2 * RasterSnapshot.tileDimension

    let id: ThumbnailRequest
    let cell: CGRect
    let sample: CGRect

    static func covering(_ visible: CGRect, of revision: RasterRevision, shownIn bounds: CGRect, pixelsPerPoint: CGFloat) -> [Self] {
        let picture = CGRect(origin: .zero, size: revision.bounds.size)
        let density = CGSize(width: picture.width / bounds.width, height: picture.height / bounds.height)
        let reduction = exp2(max(0, floor(log2(min(density.width, density.height) / pixelsPerPoint))))
        let side = CGFloat(Self.side) * reduction
        let shown = visible.intersection(bounds)
        func steps(_ lower: CGFloat, _ upper: CGFloat, _ density: CGFloat) -> Range<Int> {
            let first = Int(exactly: floor(lower * density / side)) ?? 0
            let last = Int(exactly: ceil(upper * density / side)) ?? 0
            return first..<max(first, last)
        }
        func placed(_ pixels: CGRect) -> CGRect {
            let (left, right) = (bounds.minX + pixels.minX / density.width, bounds.minX + pixels.maxX / density.width)
            let (top, bottom) = (bounds.minY + pixels.minY / density.height, bounds.minY + pixels.maxY / density.height)
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        let cells =
            shown.isEmpty || !side.isFinite
            ? []
            : product(steps(shown.minY - bounds.minY, shown.maxY - bounds.minY, density.height), steps(shown.minX - bounds.minX, shown.maxX - bounds.minX, density.width)).map { row, column in
                CGRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side)
            }
        return cells.compactMap { cell in
            let owned = cell.intersection(picture)
            let sampled = CGRect(origin: cell.origin, size: CGSize(width: side + reduction, height: side + reduction)).intersection(picture)
            let longestSide = Int((max(sampled.width, sampled.height) / reduction).rounded(.up))
            return owned.isEmpty ? nil : Self(id: ThumbnailRequest(raster: revision, maximumPixelDimension: longestSide, region: sampled), cell: placed(owned), sample: placed(sampled))
        }
    }
}

private struct RasterCell: View {
    let tile: RasterTile
    let preview: Image?
    let bounds: CGRect
    let scale: CGFloat
    let interpolation: Image.Interpolation

    var body: some View {
        FetchedImage(tile.id, scale: 1) { phase in
            let shown = (try? phase?.get()).map { ($0, tile.sample) } ?? preview.map { ($0, bounds) }
            shown.map { image, frame in
                image.interpolation(interpolation).resizable().frame(width: frame.width * scale, height: frame.height * scale).offset(
                    x: (frame.minX - tile.cell.minX) * scale, y: (frame.minY - tile.cell.minY) * scale)
            }
        }.frame(width: tile.cell.width * scale, height: tile.cell.height * scale, alignment: .topLeading).clipped(antialiased: false).offset(
            x: (tile.cell.minX - bounds.minX) * scale, y: (tile.cell.minY - bounds.minY) * scale
        ).transaction { transaction in transaction.animation = nil }
    }
}

private struct TiledRaster: View {
    let revision: RasterRevision
    let previewDimension: Int
    let tiles: [RasterTile]
    let bounds: CGRect
    let scale: CGFloat
    let interpolation: Image.Interpolation

    var body: some View {
        FetchedImage(ThumbnailRequest(raster: revision, maximumPixelDimension: previewDimension), scale: 1) { phase in
            let preview = try? phase?.get()
            ZStack(alignment: .topLeading) {
                (tiles.isEmpty ? preview : nil)?.interpolation(interpolation).resizable()
                ForEach(tiles) { tile in RasterCell(tile: tile, preview: preview, bounds: bounds, scale: scale, interpolation: interpolation) }
            }.frame(width: bounds.width * scale, height: bounds.height * scale, alignment: .topLeading)
        }.id(revision).environment(\.layoutDirection, .leftToRight)
    }
}
