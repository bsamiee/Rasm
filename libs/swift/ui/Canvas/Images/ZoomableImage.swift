internal import AVFoundation
internal import Algorithms
public import CoreGraphics
internal import Desktop
internal import Encoding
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
    @Environment(\.canvasNavigation) private var navigation
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover

    @Binding private var scale: CGFloat

    @State private var viewport: CanvasViewport
    @State private var applied: ImageLayoutInput?
    @State private var imageBounds: CGRect = .zero

    private let source: Source
    private let shortcuts: CanvasZoomShortcuts
    private let label: Text?

    public init(_ image: Image, size: CGSize, scale: Binding<CGFloat>, label: Text? = nil, shortcuts: CanvasZoomShortcuts = .init()) {
        self.init(source: .display(image, size), scale: scale, label: label, shortcuts: shortcuts)
    }

    public init(_ raster: RasterRevision, scale: Binding<CGFloat>, label: Text? = nil, interactions: ImageInteractions? = nil, shortcuts: CanvasZoomShortcuts = .init()) {
        self.init(source: .raster(raster, interactions), scale: scale, label: label, shortcuts: shortcuts)
    }

    private init(source: Source, scale: Binding<CGFloat>, label: Text?, shortcuts: CanvasZoomShortcuts) {
        self.source = source
        self.label = label
        self.shortcuts = shortcuts
        _scale = scale
        let initial = scale.wrappedValue.isFinite ? scale.wrappedValue : 1
        _viewport = State(initialValue: CanvasViewport(scale: initial, followsFit: initial == 1) ?? CanvasViewport())
    }

    private var input: ImageLayoutInput { ImageLayoutInput(pixelSize: source.pixelSize, scaleRange: canvasStyle.image.scaleRange, requestedScale: scale.isFinite ? scale : nil) }

    // --- [PRESENTATION]

    public var body: some View {
        let style = canvasStyle.image
        let extent = CanvasExtent(content: imageBounds, fit: input.fit, rubberBand: style.rubberBand)
        let zooms = isEnabled && navigation.contains(.magnify) && style.zoomTapCount > 0 && !style.zoomInputKinds.isEmpty
        let isClose = viewport.scale > extent.fit.maximumScale * max(1, canvasStyle.smartZoomTolerance)
        let tap = SpatialTapGesture(count: max(1, style.zoomTapCount), coordinateSpace: .canvasViewport, inputKinds: style.zoomInputKinds)
        InfiniteCanvas(
            viewport: Binding(get: { viewport }, set: { reconcile($0.viewportSize, $0.backingScale, replacing: $0) }), within: extent, shortcuts: shortcuts,
            onResize: { size, scale in reconcile(size, scale) }, content: imageContent,
            background: { _ in
                Color.clear.contentShape(Rectangle()).gesture(
                    tap.onEnded { value in
                        let target = viewport.settled.magnifying(at: value.location, onto: nil, within: extent, style: canvasStyle)
                        $viewport.commit(value.location.isFinite ? viewport.flying(to: target) : viewport)
                    }, isEnabled: zooms
                ).pointerStyle(zooms && style.zoomInputKinds.contains(.pointer) && style.showsZoomPointer && !suppressesPointerHover ? (isClose ? .zoomOut : .zoomIn) : nil)
            }
        ).environment(\.canvasStyle.zoomStepFactor, style.stepFactor).onChange(of: input, initial: true) { reconcile(viewport.viewportSize, viewport.backingScale) }
    }

    @ContentBuilder private func imageContent(_ region: CanvasRegion) -> some View {
        let style = canvasStyle.image
        let pixelScale = source.pixelSize.map { size in region.scale * imageBounds.width / size.width } ?? region.scale
        let interpolation: Image.Interpolation = pixelScale * region.backingScale >= style.nearestSamplingMinimumZoom ? .none : .high
        let visible = region.world.intersection(imageBounds)
        let grid = style.pixelGrid.flatMap { grid in grid.showsUnits(at: pixelScale) && pixelScale > 0 && visible.isFiniteNonEmpty ? grid : nil }
        switch source {
        case .display(let image, _):
            image.interpolation(interpolation).resizable().scaledToFit().accessibilityIgnoresInvertColors().accessibilityLabel(label ?? Text(verbatim: ""), isEnabled: label != nil).allowsHitTesting(
                false
            ).canvasPlacement(.bounds(imageBounds))
        case .raster(let revision, let interactions):
            let limit = max(1, style.maximumPreviewPixelDimension)
            let preview = ImagePixelBucket.resolve(endpointSize: imageBounds.size, displayScale: region.backingScale, naturalPixelSize: revision.bounds.size, maximumAllowedDimension: limit)
            let extent = max(imageBounds.width, imageBounds.height) * region.effectiveBackingScale
            let needsDetail = min(extent, max(revision.bounds.width, revision.bounds.height)) > CGFloat(preview.maximumPixelDimension)
            let tiles = needsDetail ? RasterTile.covering(region.world, of: revision, shownIn: imageBounds, pixelsPerPoint: region.effectiveBackingScale) : []
            TiledRaster(revision: revision, previewDimension: preview.maximumPixelDimension, tiles: tiles, bounds: imageBounds, scale: region.scale, interpolation: interpolation).allowsHitTesting(
                false
            ).accessibilityIgnoresInvertColors().accessibilityElement(children: .ignore).accessibilityAddTraits(.isImage).accessibilityLabel(label ?? Text(verbatim: "")).accessibilityHidden(
                label == nil
            ).imageInteractions(interactions, in: ThumbnailRequest(raster: revision, maximumPixelDimension: limit)).canvasPlacement(.bounds(imageBounds))
        }
        grid.flatMap { grid in
            let offset = CGPoint(x: (imageBounds.minX - visible.minX) * region.scale, y: (imageBounds.minY - visible.minY) * region.scale)
            let size = CGSize(width: visible.width * region.scale, height: visible.height * region.scale)
            return CanvasViewport(offset: offset, scale: pixelScale, backingScale: region.backingScale, viewportSize: size, scaleRange: pixelScale...pixelScale).map { pixels in
                CanvasGrid(viewport: pixels, grid: grid).canvasPlacement(.bounds(visible))
            }
        }
    }

    // --- [LAYOUT]

    private func reconcile(_ size: CGSize, _ displayScale: CGFloat, replacing proposed: CanvasViewport? = nil) {
        let next = input
        let resized = viewport.viewportSize != size || viewport.backingScale != displayScale || next.pixelSize != applied?.pixelSize || next.scaleRange != applied?.scaleRange
        switch proposed {
        case nil where !resized && applied == next: ()
        default:
            let requested = applied?.requestedScale == next.requestedScale || next.requestedScale == viewport.scale ? nil : next.requestedScale
            let position = proposed ?? viewport
            let bounds = resized ? next.bounds(in: size) : imageBounds
            let placed = resized ? next.placing(position, from: imageBounds, to: bounds, size: size, displayScale: displayScale) : position
            let target = requested.map { placed.settled.transformed(to: $0, anchoredAt: placed.center).constrained(to: bounds) } ?? placed
            $imageBounds.commit(bounds)
            $applied.commit(next)
            $viewport.commit(target)
            $scale.commit(target.scale)
        }
    }
}

private struct ImageLayoutInput: Equatable {
    let pixelSize: CGSize?
    let scaleRange: ClosedRange<CGFloat>
    let requestedScale: CGFloat?

    func bounds(in size: CGSize) -> CGRect {
        let view = CGRect(origin: .zero, size: size.isPositiveFinite ? size : .zero)
        let fitted = pixelSize.map { pixels in AVMakeRect(aspectRatio: pixels, insideRect: view).size } ?? view.size
        return CGRect(origin: .zero, size: view.isEmpty || !fitted.isFinite ? .zero : fitted)
    }

    var fit: CanvasFit { CanvasFit(maximumScale: CGFloat(1)[within: scaleRange]) }

    func placing(_ viewport: CanvasViewport, from previous: CGRect, to imageBounds: CGRect, size: CGSize, displayScale: CGFloat) -> CanvasViewport {
        func placed(_ position: CanvasViewport) -> CanvasViewport {
            let configured = position.replacing(backingScale: displayScale, viewportSize: size, scaleRange: scaleRange) ?? position.resized(to: size, backingScale: displayScale)
            let center = position.center.applying(position.viewportToWorld)
            let share = previous.isEmpty ? CGPoint(x: 0.5, y: 0.5) : CGPoint(x: (center.x - previous.minX) / previous.width, y: (center.y - previous.minY) / previous.height)
            let anchor = CGPoint(x: imageBounds.minX + share.x * imageBounds.width, y: imageBounds.minY + share.y * imageBounds.height)
            let isMoved = !imageBounds.isEmpty && (previous != imageBounds || position.viewportSize != size || position.scale != configured.scale)
            let framed = position.followsFit ? configured.fitted(to: imageBounds, policy: fit) : configured.centering(on: anchor).constrained(to: imageBounds)
            return isMoved ? framed ?? configured : configured
        }
        let settled = placed(viewport.settled)
        return viewport.requested.map { settled.flying(to: placed($0)) } ?? settled
    }
}

struct RasterTile: Identifiable {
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
        let rows = steps(shown.minY - bounds.minY, shown.maxY - bounds.minY, density.height)
        let columns = steps(shown.minX - bounds.minX, shown.maxX - bounds.minX, density.width)
        return shown.isEmpty || !side.isFinite
            ? []
            : product(rows, columns).compactMap { row, column in
                let cell = CGRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side)
                let owned = cell.intersection(picture)
                let sampled = CGRect(origin: cell.origin, size: CGSize(width: side + reduction, height: side + reduction)).intersection(picture)
                let longestSide = Int(exactly: (max(sampled.width, sampled.height) / reduction).rounded(.up))
                return owned.isEmpty ? nil : longestSide.map { Self(id: ThumbnailRequest(raster: revision, maximumPixelDimension: $0, region: sampled), cell: placed(owned), sample: placed(sampled)) }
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

    var body: some View {
        FetchedImage(ThumbnailRequest(raster: revision, maximumPixelDimension: previewDimension), scale: 1) { phase in
            let preview = phase?.success
            ZStack(alignment: .topLeading) {
                (tiles.isEmpty ? preview : nil)?.interpolation(interpolation).resizable()
                ForEach(tiles) { tile in cell(tile, preview: preview) }
            }.frame(width: bounds.width * scale, height: bounds.height * scale, alignment: .topLeading)
        }.id(revision).environment(\.layoutDirection, .leftToRight)
    }

    private func cell(_ tile: RasterTile, preview: Image?) -> some View {
        FetchedImage(tile.id, scale: 1) { phase in
            let shown = phase?.success.map { ($0, tile.sample) } ?? preview.map { ($0, bounds) }
            shown.map { image, frame in
                image.interpolation(interpolation).resizable().frame(width: frame.width * scale, height: frame.height * scale).offset(
                    x: (frame.minX - tile.cell.minX) * scale, y: (frame.minY - tile.cell.minY) * scale)
            }
        }.frame(width: tile.cell.width * scale, height: tile.cell.height * scale, alignment: .topLeading).clipped(antialiased: false).offset(
            x: (tile.cell.minX - bounds.minX) * scale, y: (tile.cell.minY - bounds.minY) * scale
        ).transaction { transaction in transaction.animation = nil }
    }
}
