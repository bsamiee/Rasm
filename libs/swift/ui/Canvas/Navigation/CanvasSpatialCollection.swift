public import CoreGraphics
public import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CanvasSpatialCollection<ID: Hashable & Sendable, Content: View>: View {
    @State private var query = CanvasSpatialQuery<ID>()

    private let region: CanvasRegion
    private let index: SpatialIndex<ID>
    private let viewportMargin: CGFloat
    private let pinned: Set<ID>
    private let content: (SpatialIndex<ID>.Entry) -> Content

    public init(region: CanvasRegion, index: SpatialIndex<ID>, viewportMargin: CGFloat = 96, pinned: Set<ID> = [], @ContentBuilder content: @escaping (SpatialIndex<ID>.Entry) -> Content) {
        self.region = region
        self.index = index
        self.viewportMargin = viewportMargin
        self.pinned = pinned
        self.content = content
    }

    public var body: some View { ForEach(query.entries(in: region, margin: viewportMargin, of: index, retaining: pinned)) { entry in content(entry) } }
}

@MainActor private final class CanvasSpatialQuery<ID: Hashable & Sendable> {
    private var visible: (region: CanvasRegion, margin: CGFloat, index: SpatialIndex<ID>, entries: [SpatialIndex<ID>.Entry])?
    private var pinned: (ids: Set<ID>, index: SpatialIndex<ID>, entries: [SpatialIndex<ID>.Entry])?

    func entries(in region: CanvasRegion, margin: CGFloat, of index: SpatialIndex<ID>, retaining ids: Set<ID>) -> [SpatialIndex<ID>.Entry] {
        let seen = visible.flatMap { $0.region == region && $0.margin == margin && $0.index == index ? $0.entries : nil } ?? region.entries(in: index, margin: margin)
        let held = pinned.flatMap { $0.ids == ids && $0.index == index ? $0.entries : nil } ?? ids.compactMap(index.entry(for:)).sorted { lhs, rhs in lhs.order < rhs.order }
        visible = (region, margin, index, seen)
        pinned = (ids, index, held)
        return held.isEmpty ? seen : seen.merged(with: held) { lhs, rhs in lhs.order < rhs.order }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    func merged(with other: Self, by precedes: @escaping (Element, Element) -> Bool) -> Self {
        Self(
            sequence(state: (self[...], other[...])) { rest in
                switch (rest.0.first, rest.1.first) {
                case (let first?, let second?) where !precedes(second, first):
                    rest.1 = rest.1.dropFirst(precedes(first, second) ? 0 : 1)
                    return rest.0.popFirst()
                case (_, .some): return rest.1.popFirst()
                case (_, nil): return rest.0.popFirst()
                }
            })
    }
}
