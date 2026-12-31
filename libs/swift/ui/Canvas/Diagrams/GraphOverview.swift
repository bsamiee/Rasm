internal import Algorithms
internal import Color
internal import ColorUI
public import CoreGraphics
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphOverview: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.theme.radii.control) private var cornerRadius

    private let nodes: [(frame: CGRect, highlighted: Bool)]
    private let extent: CanvasExtent

    @Binding private var viewport: CanvasViewport

    public init(nodes: [(frame: CGRect, highlighted: Bool)], viewport: Binding<CanvasViewport>, within extent: CanvasExtent) {
        self.nodes = nodes
        self.extent = extent
        _viewport = viewport
    }

    public var body: some View {
        let size = graphStyle.overview.size
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let overview = CanvasViewport().resized(to: size, backingScale: 1)
        let projection = extent.content.flatMap { overview.fitted(to: $0, policy: CanvasFit(margin: graphStyle.overview.margin, maximumScale: .infinity)) }
        let (plain, highlighted) = nodes.partitioned(by: \.highlighted)
        let pan = { (value: DragGesture.Value) in
            viewport = projection.map { fitted in viewport.centering(on: value.location.applying(fitted.viewportToWorld)).constrained(to: extent.region) } ?? viewport
        }

        ZStack(alignment: .topLeading) {
            projection.map { fitted in
                GraphMap(plain: plain.map(\.frame), highlighted: highlighted.map(\.frame), transform: fitted.worldToViewport, colors: [palette[.border].swiftUIColor, palette[.accent].swiftUIColor])
                    .equatable().overlay { Path(viewport.bounds).applying(viewport.viewportToWorld.concatenating(fitted.worldToViewport)).stroke(palette[.primary].swiftUIColor, lineWidth: 1) }
            }
        }.environment(\.layoutDirection, .leftToRight).frame(width: size.width, height: size.height, alignment: .topLeading).background(palette[.panel].swiftUIColor, in: shape).clipShape(shape)
            .hairlineBorder(palette[.border].swiftUIColor, in: shape).contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged(pan).onEnded(pan)).accessibilityElement(
                children: .ignore
            ).accessibilityLabel(Text("Graph Overview", bundle: .module)).accessibilityScrollAction { edge in
                let (direction, size) = (edge.outwardNormal, viewport.viewportSize)
                viewport = viewport.translated(by: CGSize(width: -direction.dx * size.width, height: -direction.dy * size.height)).constrained(to: extent.region)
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
