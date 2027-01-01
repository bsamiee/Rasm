internal import Algorithms
internal import Color
internal import ColorUI
public import CoreGraphics
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphOverview: View {
    @Environment(\.graphStyle.overview) private var style
    @Environment(\.canvasStyle.transformInputKinds) private var inputs
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.theme.radii.control) private var cornerRadius
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.canvasProjection) private var canvasProjection
    @Environment(\.canvasNavigation) private var navigation
    @Environment(\.isEnabled) private var isEnabled

    private let layers: (plain: [CGRect], highlighted: [CGRect])
    private let extent: CanvasExtent

    @Binding private var viewport: CanvasViewport

    public init(nodes: [(frame: CGRect, highlighted: Bool)], viewport: Binding<CanvasViewport>, within extent: CanvasExtent) {
        self.init(layers: Self.layers(of: nodes), viewport: viewport, within: extent)
    }

    init(layers: (plain: [CGRect], highlighted: [CGRect]), viewport: Binding<CanvasViewport>, within extent: CanvasExtent) {
        self.layers = layers
        self.extent = extent
        _viewport = viewport
    }

    static func layers(of nodes: [(frame: CGRect, highlighted: Bool)]) -> (plain: [CGRect], highlighted: [CGRect]) {
        let (plain, highlighted) = nodes.partitioned(by: \.highlighted)
        return (plain.map(\.frame), highlighted.map(\.frame))
    }

    public var body: some View {
        let size = style.size
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let overview = CanvasViewport().resized(to: size, backingScale: 1)
        let projection = extent.content.flatMap { overview.fitted(to: $0, policy: CanvasFit(margin: style.margin, maximumScale: .infinity)) }
        let placed = canvasProjection?.viewport ?? viewport
        let pans = isEnabled && navigation.contains(.pan) && projection != nil
        let pan = { (value: DragGesture.Value) in
            $viewport.commit(projection.map { fitted in viewport.centering(on: value.location.applying(fitted.viewportToWorld)).constrained(to: extent.region) } ?? viewport)
        }

        ZStack(alignment: .topLeading) {
            projection.map { fitted in
                GraphMap(plain: layers.plain, highlighted: layers.highlighted, transform: fitted.worldToViewport, colors: [palette[style.node].swiftUIColor, palette[style.highlight].swiftUIColor])
                    .equatable().overlay {
                        Path(placed.bounds).applying(placed.viewportToWorld.concatenating(fitted.worldToViewport)).stroke(
                            palette[style.viewport].swiftUIColor, lineWidth: style.viewportLineWidth ?? hairline)
                    }
            }
        }.environment(\.layoutDirection, .leftToRight).frame(width: size.width, height: size.height, alignment: .topLeading).background(
            style.fill.map { palette[$0].swiftUIColor } ?? .clear, in: shape
        ).clipShape(shape).hairlineBorder(palette[.border].swiftUIColor, in: shape).contentShape(Rectangle()).gesture(
            DragGesture(minimumDistance: 0, inputKinds: inputs).onChanged(pan).onEnded(pan), isEnabled: pans && !inputs.isEmpty
        ).accessibilityElement(children: .ignore).accessibilityLabel(Text("Graph Overview", bundle: .module)).accessibilityScrollAction { edge in
            let (direction, size) = (edge.outwardNormal, viewport.viewportSize)
            $viewport.commit(pans ? viewport.translated(by: CGSize(width: -direction.dx * size.width, height: -direction.dy * size.height)).constrained(to: extent.region) : viewport)
        }
    }
}

private struct GraphMap: View, Equatable {
    let plain: [CGRect]
    let highlighted: [CGRect]
    let transform: CGAffineTransform
    let colors: [SwiftUI.Color]

    var body: some View {
        SwiftUI.Canvas { graphics, _ in zip([plain, highlighted], colors).forEach { frames, color in graphics.fill(Path { path in path.addRects(frames, transform: transform) }, with: .color(color)) }
        }
    }
}
