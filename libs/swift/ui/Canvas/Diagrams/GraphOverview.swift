internal import Algorithms
internal import Color
internal import ColorUI
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphOverview: View {
    @Environment(\.graphStyle.overview) private var style
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.theme.radii.control) private var cornerRadius
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.canvasProjection) private var canvasProjection
    @Environment(\.canvasNavigation) private var navigation
    @Environment(\.isEnabled) private var isEnabled

    private let layers: (plain: [CGRect], highlighted: [CGRect])
    private let extent: CanvasExtent

    @Binding private var viewport: CanvasViewport
    @FocusState private var focused: Bool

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
        let size = style.size.isPositiveFinite ? style.size : .zero
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let projection = extent.content.flatMap(style.projection(of:))
        let placed = canvasProjection?.viewport ?? viewport
        let viewportToWorld = placed.viewportToWorld
        let center = placed.center.applying(viewportToWorld)
        let inputs = canvasStyle.transformInputKinds
        let pans = isEnabled && navigation.contains(.pan) && projection != nil
        let keyboard = pans && navigation.contains(.keyboard)
        func pan(_ value: DragGesture.Value) {
            switch projection {
            case let fitted? where pans:
                focused = keyboard
                let target = viewport.centering(on: value.location.applying(fitted.viewportToWorld))
                $viewport.commit(target.constrained(to: extent.region).keepingFit(of: viewport))
            default: ()
            }
        }

        let drawing = projection.map { fitted in
            let transform = fitted.worldToViewport
            let map = GraphMap(plain: layers.plain, highlighted: layers.highlighted, transform: transform, node: palette[style.node].swiftUIColor, highlight: palette[style.highlight].swiftUIColor)
            let outline = Path(placed.bounds).applying(viewportToWorld.concatenating(transform)).stroke(palette[style.viewport].swiftUIColor, lineWidth: style.viewportLineWidth ?? hairline)
            return map.equatable().overlay { outline }
        }
        let panel = drawing.frame(width: size.width, height: size.height, alignment: .topLeading).background(style.fill.map { palette[$0].swiftUIColor } ?? .clear, in: shape).clipShape(shape)
            .hairlineBorder(palette[.border].swiftUIColor, in: shape)
        return panel.contentShape(Rectangle()).focusable(keyboard, interactions: .edit).focused($focused).focusVisibleRing(isFocused: focused, in: shape).gesture(
            DragGesture(minimumDistance: 0, inputKinds: inputs).onChanged(pan).onEnded(pan), isEnabled: pans && !inputs.isEmpty
        ).onFieldKey(KeyEquivalent.arrows) { press in
            let held = press.heldModifiers
            let step = canvasStyle.keyboardNudgeStep * (held.contains(.shift) ? canvasStyle.shiftNudgeMultiplier : 1)
            let edge = keyboard && held.isSubset(of: .shift) ? press.key.edge(in: .leftToRight) : nil
            return switch (edge, projection) {
            case (let edge?, let fitted?): move(toward: edge, by: CGSize(width: step, height: step).applying(fitted.viewportToWorld))
            default: false
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(Text("Graph Overview", bundle: .module)).accessibilityValue(
            Text("\(Text(Double(center.x), format: .number)); \(Text(Double(center.y), format: .number))", bundle: .module), isEnabled: projection != nil
        ).accessibilityScrollAction { edge in move(toward: edge, by: pans ? placed.visibleWorldBounds().size : nil) }.environment(\.layoutDirection, .leftToRight)
    }

    @discardableResult private func move(toward edge: Edge, by step: CGSize?) -> Bool {
        switch step {
        case let step? where step.isPositiveFinite:
            let start = viewport
            let normal = edge.outwardNormal
            let movement = CGSize(width: -normal.dx * step.width, height: -normal.dy * step.height)
            let next = start.translated(by: movement.applying(start.worldToViewport)).constrained(to: extent.region)
            $viewport.commit(next.keepingFit(of: start))
            return viewport != start
        default: return false
        }
    }
}

private struct GraphMap: View, Equatable {
    let plain: [CGRect]
    let highlighted: [CGRect]
    let transform: CGAffineTransform
    let node: SwiftUI.Color
    let highlight: SwiftUI.Color

    var body: some View {
        SwiftUI.Canvas { graphics, _ in
            graphics.fill(Path { $0.addRects(plain, transform: transform) }, with: .color(node))
            graphics.fill(Path { $0.addRects(highlighted, transform: transform) }, with: .color(highlight))
        }
    }
}
