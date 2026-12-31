public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LayoutThatFits: Layout {
    public struct CacheData: ~Sendable {
        fileprivate let layouts: [AnyLayout]
        fileprivate var layoutCaches: [AnyLayout.Cache]
        fileprivate var selection: (axes: Axis.Set, proposal: ProposedViewSize, index: Int, size: CGSize)?
    }

    private let axes: Axis.Set
    private let layouts: [AnyLayout]

    public init(_ layouts: [AnyLayout], in axes: Axis.Set = [.horizontal, .vertical]) {
        self.axes = axes
        self.layouts = layouts
    }

    public init<each L: Layout>(_ layout: repeat each L) { self.init(in: [.horizontal, .vertical], repeat each layout) }

    public init<each L: Layout>(in axes: Axis.Set, _ layout: repeat each L) {
        var collected: [AnyLayout] = []
        _ = (repeat collected.append(AnyLayout(each layout)))
        self.init(collected, in: axes)
    }

    public func makeCache(subviews: Subviews) -> CacheData { CacheData(layouts: layouts, layoutCaches: layouts.map { layout in layout.makeCache(subviews: subviews) }) }
    public func updateCache(_ cache: inout CacheData, subviews: Subviews) { prepare(&cache, for: subviews, refreshing: true) }
    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize { selectLayout(for: proposal, subviews: subviews, cache: &cache)?.size ?? .zero }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        switch selectLayout(for: proposal, subviews: subviews, cache: &cache)?.index {
        case let index?: layouts[index].placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache.layoutCaches[index])
        case nil: break
        }
    }

    public func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
        selectLayout(for: proposal, subviews: subviews, cache: &cache).flatMap { choice in
            layouts[choice.index].explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache.layoutCaches[choice.index])
        }
    }

    public func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
        selectLayout(for: proposal, subviews: subviews, cache: &cache).flatMap { choice in
            layouts[choice.index].explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache.layoutCaches[choice.index])
        }
    }

    public func spacing(subviews: Subviews, cache: inout CacheData) -> ViewSpacing {
        prepare(&cache, for: subviews)
        return layouts.indices.reduce(.zero) { spacing, index in spacing.union(layouts[index].spacing(subviews: subviews, cache: &cache.layoutCaches[index])) }
    }

    private func prepare(_ cache: inout CacheData, for subviews: Subviews, refreshing: Bool = false) {
        switch cache.layouts {
        case let previous where !layouts.isTriviallyIdentical(to: previous): cache = makeCache(subviews: subviews)
        case _ where refreshing:
            cache.selection = nil
            layouts.indices.forEach { index in layouts[index].updateCache(&cache.layoutCaches[index], subviews: subviews) }
        default: break
        }
    }

    private func selectLayout(for proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> (index: Int, size: CGSize)? {
        prepare(&cache, for: subviews)
        switch (cache.selection, layouts.indices.last) {
        case (let selection?, _) where selection.axes == axes && selection.proposal == proposal: return (selection.index, selection.size)
        case (_, nil): return nil
        case (_, let last?):
            let (horizontal, vertical) = (axes.contains(.horizontal), axes.contains(.vertical))
            let maxWidth = horizontal ? proposal.width?.nonnegativeFinite ?? .infinity : .infinity
            let maxHeight = vertical ? proposal.height?.nonnegativeFinite ?? .infinity : .infinity
            let ideal = ProposedViewSize(width: horizontal ? nil : proposal.width, height: vertical ? nil : proposal.height)
            let index =
                maxWidth.isInfinite && maxHeight.isInfinite
                ? 0
                : layouts.indices.dropLast().first { index in
                    let size = layouts[index].sizeThatFits(proposal: ideal, subviews: subviews, cache: &cache.layoutCaches[index])
                    return size.width <= maxWidth && size.height <= maxHeight
                } ?? last
            let size = layouts[index].sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache.layoutCaches[index])
            cache.selection = (axes, proposal, index, size)
            return (index, size)
        }
    }
}
