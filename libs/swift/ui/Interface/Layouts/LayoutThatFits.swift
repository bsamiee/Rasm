public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct LayoutThatFits: Layout {
    // --- [CACHE]

    fileprivate enum ConfigurationSignature: Equatable {
        case typed(axes: Axis.Set, types: [ObjectIdentifier])
        case erased(axes: Axis.Set, count: Int)
    }

    public struct CacheData: ~Sendable {
        fileprivate let signature: ConfigurationSignature
        var layoutCaches: [AnyLayout.Cache]
        fileprivate var selection: Selection?
    }

    fileprivate struct Selection {
        let proposal: ProposedViewSize
        let index: Int
        let size: CGSize
    }

    // --- [CANDIDATES]

    private let axes: Axis.Set
    private let layouts: [AnyLayout]
    private let signature: ConfigurationSignature

    public init(_ layouts: [AnyLayout], in axes: Axis.Set = [.horizontal, .vertical]) {
        self.axes = axes
        self.layouts = layouts
        self.signature = .erased(axes: axes, count: layouts.count)
    }

    public init<each L: Layout>(_ layout: repeat each L) { self.init(in: [.horizontal, .vertical], repeat each layout) }

    public init<each L: Layout>(in axes: Axis.Set, _ layout: repeat each L) {
        self.axes = axes
        var collected: [AnyLayout] = []
        var types: [ObjectIdentifier] = []
        _ = (repeat collected.append(AnyLayout(each layout)))
        _ = (repeat types.append(ObjectIdentifier(type(of: each layout))))
        layouts = collected
        signature = .typed(axes: axes, types: types)
    }

    // --- [LAYOUT]

    public func makeCache(subviews: Subviews) -> CacheData { CacheData(signature: signature, layoutCaches: layouts.map { layout in layout.makeCache(subviews: subviews) }) }

    public func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        switch (cache.signature, signature) {
        case (.typed, .typed) where cache.signature == signature && cache.layoutCaches.count == layouts.count:
            layouts.indices.forEach { index in layouts[index].updateCache(&cache.layoutCaches[index], subviews: subviews) }
            cache.selection = nil
        default: cache = makeCache(subviews: subviews)
        }
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize { selectLayout(for: proposal, subviews: subviews, cache: &cache)?.size ?? .zero }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: ()) { layout, layoutCache in
            layout.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &layoutCache)
        }
    }

    public func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: nil) { layout, layoutCache in
            layout.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &layoutCache)
        }
    }

    public func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGFloat? {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: nil) { layout, layoutCache in
            layout.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &layoutCache)
        }
    }

    public func spacing(subviews: Subviews, cache: inout CacheData) -> ViewSpacing {
        cache = isCompatibleCache(cache) ? cache : makeCache(subviews: subviews)
        return layouts.indices.reduce(.zero) { spacing, index in spacing.union(layouts[index].spacing(subviews: subviews, cache: &cache.layoutCaches[index])) }
    }

    // --- [SELECTION]

    private func isCompatibleCache(_ cache: CacheData) -> Bool { cache.signature == signature && cache.layoutCaches.count == layouts.count }

    private func withSelectedLayout<Result>(for proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData, fallback: Result, body: (AnyLayout, inout AnyLayout.Cache) -> Result) -> Result
    {
        switch selectLayout(for: proposal, subviews: subviews, cache: &cache) {
        case let selected?: body(layouts[selected.index], &cache.layoutCaches[selected.index])
        case nil: fallback
        }
    }

    private func selectLayout(for proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> Selection? {
        cache = isCompatibleCache(cache) ? cache : makeCache(subviews: subviews)
        switch (cache.selection, layouts.indices.last) {
        case (let selection?, _) where selection.proposal == proposal: return selection
        case (_, nil): return nil
        case (_, let last?):
            let maxWidth = axes.contains(.horizontal) ? proposal.width ?? .infinity : .infinity
            let maxHeight = axes.contains(.vertical) ? proposal.height ?? .infinity : .infinity
            let ideal = ProposedViewSize(width: axes.contains(.horizontal) ? nil : proposal.width, height: axes.contains(.vertical) ? nil : proposal.height)
            let index =
                maxWidth.isInfinite && maxHeight.isInfinite
                ? 0
                : layouts.indices.dropLast().first { index in
                    let size = layouts[index].sizeThatFits(proposal: ideal, subviews: subviews, cache: &cache.layoutCaches[index])
                    return size.width <= maxWidth && size.height <= maxHeight
                } ?? last
            let size = layouts[index].sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache.layoutCaches[index])
            let selected = Selection(proposal: proposal, index: index, size: size)
            cache.selection = selected
            return selected
        }
    }
}
