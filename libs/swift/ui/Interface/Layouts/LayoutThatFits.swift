public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct LayoutThatFits: Layout {
    // --- [CACHE]

    public struct CacheData: ~Sendable {
        var layoutCaches: [AnyLayout.Cache]
        var selectedIndex: Int = 0
        var lastProposal: ProposedViewSize?
    }

    // --- [CANDIDATES]

    public let axes: Axis.Set
    public let layouts: [AnyLayout]

    public init(_ layouts: [AnyLayout], in axes: Axis.Set = [.horizontal, .vertical]) {
        self.axes = axes
        self.layouts = layouts
    }

    public init<each L: Layout>(_ layout: repeat each L) {
        self.init(in: [.horizontal, .vertical], repeat each layout)
    }

    public init<each L: Layout>(in axes: Axis.Set, _ layout: repeat each L) {
        self.axes = axes
        var collected: [AnyLayout] = []
        for candidate in repeat each layout {
            collected.append(AnyLayout(candidate))
        }
        layouts = collected
    }

    // --- [LAYOUT]

    public func makeCache(subviews: Subviews) -> CacheData {
        CacheData(layoutCaches: layouts.map { layout in layout.makeCache(subviews: subviews) })
    }

    public func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        guard cache.layoutCaches.count == layouts.count else {
            cache = makeCache(subviews: subviews)
            return
        }
        for index in layouts.indices {
            layouts[index].updateCache(&cache.layoutCaches[index], subviews: subviews)
        }
        cache.lastProposal = nil
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: .zero) { layout, resolved, layoutCache in
            layout.sizeThatFits(proposal: resolved, subviews: subviews, cache: &layoutCache)
        }
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: (), in: bounds) { layout, resolved, layoutCache in
            layout.placeSubviews(in: bounds, proposal: resolved, subviews: subviews, cache: &layoutCache)
        }
    }

    public func explicitAlignment(
        of guide: HorizontalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData,
    ) -> CGFloat? {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: nil, in: bounds) { layout, resolved, layoutCache in
            layout.explicitAlignment(of: guide, in: bounds, proposal: resolved, subviews: subviews, cache: &layoutCache)
        }
    }

    public func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData,
    ) -> CGFloat? {
        withSelectedLayout(for: proposal, subviews: subviews, cache: &cache, fallback: nil, in: bounds) { layout, resolved, layoutCache in
            layout.explicitAlignment(of: guide, in: bounds, proposal: resolved, subviews: subviews, cache: &layoutCache)
        }
    }

    public func spacing(subviews: Subviews, cache: inout CacheData) -> ViewSpacing {
        guard layouts.indices.contains(cache.selectedIndex), cache.layoutCaches.count == layouts.count else {
            return ViewSpacing()
        }
        return layouts[cache.selectedIndex].spacing(subviews: subviews, cache: &cache.layoutCaches[cache.selectedIndex])
    }

    // --- [SELECTION]

    private func withSelectedLayout<Result>(
        for proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData,
        fallback: Result,
        in bounds: CGRect? = nil,
        body: (AnyLayout, ProposedViewSize, inout AnyLayout.Cache) -> Result,
    ) -> Result {
        guard !layouts.isEmpty else { return fallback }
        let resolved = bounds.map { rect in ProposedViewSize(proposal.replacingUnspecifiedDimensions(by: rect.size)) } ?? proposal
        let selected = selectLayout(for: resolved, subviews: subviews, cache: &cache)
        return body(layouts[selected], resolved, &cache.layoutCaches[selected])
    }

    private func selectLayout(for proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> Int {
        if cache.layoutCaches.count != layouts.count {
            cache = makeCache(subviews: subviews)
        }
        if cache.lastProposal == proposal, layouts.indices.contains(cache.selectedIndex) {
            return cache.selectedIndex
        }
        let maxWidth = proposal.width ?? .infinity
        let maxHeight = proposal.height ?? .infinity
        let idealProposal = ProposedViewSize(
            width: axes.contains(.horizontal) ? nil : proposal.width,
            height: axes.contains(.vertical) ? nil : proposal.height,
        )
        let chosen =
            layouts.indices.first { index in
                let fitted = layouts[index].sizeThatFits(
                    proposal: idealProposal,
                    subviews: subviews,
                    cache: &cache.layoutCaches[index],
                )
                let fitsWidth = !axes.contains(.horizontal) || fitted.width <= maxWidth + 0.5
                let fitsHeight = !axes.contains(.vertical) || fitted.height <= maxHeight + 0.5
                return fitsWidth && fitsHeight
            } ?? (layouts.count - 1)
        let isProbe =
            proposal == .unspecified
            || [proposal.width, proposal.height].compactMap(\.self).contains { dimension in
                !dimension.isFinite || dimension == 0
            }
        if !isProbe {
            cache.selectedIndex = chosen
            cache.lastProposal = proposal
        }
        return chosen
    }
}
