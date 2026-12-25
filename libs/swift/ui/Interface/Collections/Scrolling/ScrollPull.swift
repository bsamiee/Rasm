internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable private final class ScrollPull { var distances: [Edge: CGFloat] = [:] }

private struct ScrollPullSource: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @State private var pull = ScrollPull()

    func body(content: Content) -> some View {
        content.onScrollGeometryChange(for: [Edge: CGFloat].self) { [direction] geometry in
            Edge.allCases.reduce(into: [:]) { distances, edge in
                let distance = geometry.overscroll(past: edge, layoutDirection: direction)
                distances[edge] = distance > 0 ? distance : nil
            }
        } action: { _, distances in
            pull.distances = distances
        }.environment(\.scrollPull, pull)
    }
}

private struct ScrollPullStretch: ViewModifier {
    let edge: Edge

    @Environment(\.scrollPull) private var pull

    func body(content: Content) -> some View {
        content.visualEffect { [edge, distance = pull?.distances[edge] ?? 0] artwork, proxy in
            let length = edge.isHorizontal ? proxy.size.width : proxy.size.height
            let inward = edge.opposite.outwardNormal
            return artwork.scaleEffect(1 + distance / max(1, length), anchor: UnitPoint(x: (1 + inward.dx) / 2, y: (1 + inward.dy) / 2))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var scrollPull: ScrollPull? }

extension View {
    public func tracksScrollPull() -> some View { modifier(ScrollPullSource()) }

    public func stretchesOnPull(past edge: Edge = .top) -> some View { modifier(ScrollPullStretch(edge: edge)) }
}
