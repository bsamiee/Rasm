internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FlowLineBreaking: Hashable, CaseIterable, Sendable {
    case greedy
    case balanced
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FlowLayout: Layout, Equatable {
    // --- [CACHE]

    public struct CacheData: Sendable {
        let layout: FlowLayout
        var items: [(size: CGSize, alignment: CGFloat)] = []
        var horizontalSpacings: [CGFloat] = []
        var lastWidth: CGFloat?
        var measuredSize: CGSize = .zero
        var placements: [CGRect] = []
    }

    // --- [CONFIGURATION]

    public let horizontalAlignment: HorizontalAlignment
    public let verticalAlignment: VerticalAlignment
    public let spacing: CGFloat?
    public let lineSpacing: CGFloat?
    public let lineBreaking: FlowLineBreaking

    public static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    public init(
        horizontalAlignment: HorizontalAlignment = .leading,
        verticalAlignment: VerticalAlignment = .center,
        spacing: CGFloat? = nil,
        lineSpacing: CGFloat? = nil,
        lineBreaking: FlowLineBreaking = .greedy,
    ) {
        self.horizontalAlignment = horizontalAlignment
        self.verticalAlignment = verticalAlignment
        self.spacing = spacing.flatMap { value in value.isFinite ? max(0, value) : nil }
        self.lineSpacing = lineSpacing.flatMap { value in value.isFinite ? max(0, value) : nil }
        self.lineBreaking = lineBreaking
    }

    // --- [LAYOUT]

    public func makeCache(subviews: Subviews) -> CacheData {
        measureCache(subviews: subviews)
    }

    public func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        cache = measureCache(subviews: subviews)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        arrange(width: proposal.width, subviews: subviews, cache: &cache).size
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        let result = arrange(width: proposal.width ?? bounds.width, subviews: subviews, cache: &cache)
        let slack = max(0, bounds.width - result.size.width)
        let offset: CGFloat =
            switch horizontalAlignment {
                case .center: slack * 0.5
                case .trailing: slack
                default: 0
            }
        for (subview, frame) in zip(subviews, result.placements) {
            let origin = CGPoint(x: bounds.minX + frame.minX + offset, y: bounds.minY + frame.minY)
            subview.place(
                at: origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height),
            )
        }
    }

    public func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData,
    ) -> CGFloat? {
        let placements = arrange(width: proposal.width ?? bounds.width, subviews: subviews, cache: &cache).placements
        let alignments = zip(subviews, placements).map { subview, frame in
            subview.dimensions(in: ProposedViewSize(frame.size))[explicit: guide].map { frame.minY + $0 }
        }
        return guide.combineExplicit(alignments)
    }

    // --- [MEASUREMENT]

    private func measureCache(subviews: Subviews) -> CacheData {
        let items = subviews.map { subview -> (size: CGSize, alignment: CGFloat) in
            let dimensions = subview.dimensions(in: .unspecified)
            return (CGSize(width: dimensions.width, height: dimensions.height), dimensions[verticalAlignment])
        }
        let horizontalSpacings = subviews.adjacentPairs().map { first, second in
            max(0, spacing ?? first.spacing.distance(to: second.spacing, along: .horizontal))
        }
        return CacheData(
            layout: self,
            items: items,
            horizontalSpacings: horizontalSpacings,
        )
    }

    private func arrange(
        width: CGFloat?,
        subviews: Subviews,
        cache: inout CacheData,
    ) -> (size: CGSize, placements: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        let maxWidth = width.map { width in width.isFinite ? max(0, width) : .infinity } ?? .infinity
        if cache.layout != self || cache.items.count != subviews.count {
            cache = measureCache(subviews: subviews)
        }
        if cache.lastWidth == maxWidth, cache.placements.count == subviews.count {
            return (cache.measuredSize, cache.placements)
        }

        let items = subviews.enumerated().map { index, subview -> (size: CGSize, alignment: CGFloat) in
            let cached = cache.items[index]
            guard maxWidth.isFinite, cached.size.width > maxWidth else { return cached }
            let dimensions = subview.dimensions(in: ProposedViewSize(width: maxWidth, height: nil))
            return (CGSize(width: dimensions.width, height: dimensions.height), dimensions[verticalAlignment])
        }
        let itemSizes = items.map(\.size)
        let ranges =
            switch (lineBreaking, maxWidth.isFinite) {
                case (.balanced, true):
                    balancedLineRanges(sizes: itemSizes, gaps: cache.horizontalSpacings, maxWidth: maxWidth)
                case (.greedy, _), (.balanced, false):
                    greedyLineRanges(sizes: itemSizes, gaps: cache.horizontalSpacings, maxWidth: maxWidth)
            }

        let rows = ranges.map { range -> (range: Range<Int>, width: CGFloat, height: CGFloat, alignment: CGFloat, spacing: ViewSpacing) in
            let width = rowWidth(for: range, sizes: itemSizes, gaps: cache.horizontalSpacings)
            let ascent = range.map { items[$0].alignment }.max() ?? 0
            let descent = range.map { items[$0].size.height - items[$0].alignment }.max() ?? 0
            let rowSpacing = range.reduce(ViewSpacing.zero) { accumulated, index in accumulated.union(subviews[index].spacing) }
            return (range, width, ascent + descent, ascent, rowSpacing)
        }
        let widestRow = rows.map(\.width).max() ?? 0

        let verticalGaps = rows.adjacentPairs().map { first, second in
            max(0, lineSpacing ?? first.spacing.distance(to: second.spacing, along: .vertical))
        }
        let rowYPositions = zip(rows, verticalGaps + [0]).reductions(CGFloat.zero) { currentY, entry in
            currentY + entry.0.height + entry.1
        }
        let frames = zip(rows, rowYPositions).flatMap { row, rowY in
            let freeSpace = max(0, widestRow - row.width)
            let startX: CGFloat =
                switch horizontalAlignment {
                    case .leading: 0
                    case .center: freeSpace * 0.5
                    case .trailing: freeSpace
                    default: 0
                }
            let xPositions = row.range.reductions(startX) { currentX, itemIndex in
                let gap = itemIndex + 1 < row.range.upperBound ? cache.horizontalSpacings[itemIndex] : 0
                return currentX + itemSizes[itemIndex].width + gap
            }
            return zip(row.range, xPositions).map { itemIndex, itemX in
                let size = itemSizes[itemIndex]
                return CGRect(x: itemX, y: rowY + row.alignment - items[itemIndex].alignment, width: size.width, height: size.height)
            }
        }

        let totalSize = CGSize(width: max(0, widestRow), height: max(0, rowYPositions.last ?? 0))
        cache.lastWidth = maxWidth
        cache.measuredSize = totalSize
        cache.placements = frames
        return (totalSize, frames)
    }

    private func rowWidth(for range: Range<Int>, sizes: [CGSize], gaps: [CGFloat]) -> CGFloat {
        guard !range.isEmpty else { return 0 }
        let itemsWidth = range.reduce(CGFloat.zero) { total, index in total + sizes[index].width }
        let gapsWidth = (range.lowerBound..<(range.upperBound - 1)).reduce(CGFloat.zero) { total, index in total + gaps[index] }
        return itemsWidth + gapsWidth
    }

    private func greedyLineRanges(sizes: [CGSize], gaps: [CGFloat], maxWidth: CGFloat) -> [Range<Int>] {
        let state = sizes.enumerated().reduce(
            into: (ranges: [Range<Int>](), lineStart: 0, lineWidth: CGFloat.zero)
        ) { acc, entry in
            let (index, size) = entry
            let candidate = index == acc.lineStart ? size.width : acc.lineWidth + gaps[index - 1] + size.width
            if index > acc.lineStart, candidate > maxWidth {
                acc.ranges.append(acc.lineStart..<index)
                acc.lineStart = index
                acc.lineWidth = size.width
            } else {
                acc.lineWidth = candidate
            }
        }
        return state.ranges + [state.lineStart..<sizes.count]
    }

    private func balancedLineRanges(sizes: [CGSize], gaps: [CGFloat], maxWidth: CGFloat) -> [Range<Int>] {
        let count = sizes.count
        guard count > 1 else { return [0..<count] }
        let prefixWidths: [CGFloat] = sizes.reductions(CGFloat.zero) { total, size in total + size.width }
        let prefixGaps: [CGFloat] = gaps.reductions(CGFloat.zero) { total, gap in total + gap }
        if (prefixWidths.last ?? 0) + (prefixGaps.last ?? 0) <= maxWidth { return [0..<count] }
        func widthOf(_ start: Int, _ end: Int) -> CGFloat {
            (prefixWidths[end] - prefixWidths[start]) + (end - start > 1 ? prefixGaps[end - 1] - prefixGaps[start] : 0)
        }

        let initialCosts = Array(repeating: CGFloat.infinity, count: count) + [0]
        let table = (0..<count).reversed().reduce(
            into: (cost: initialCosts, nextBreak: Array(repeating: count, count: count))
        ) { dp, start in
            let candidates = ((start + 1)...count).lazy.map { end in (end, widthOf(start, end)) }
                .prefix { end, width in end == start + 1 || width <= maxWidth }
            let best: (cost: CGFloat, end: Int) = candidates.reduce((CGFloat.infinity, start + 1)) { current, entry in
                let (end, lineWidth) = entry
                let slack = max(0, maxWidth - lineWidth)
                let badness: CGFloat = end == count ? (slack * slack * 0.05) : (slack * slack)
                let candidate = badness + dp.cost[end]
                return candidate < current.cost ? (candidate, end) : current
            }
            dp.cost[start] = best.cost
            dp.nextBreak[start] = best.end
        }

        return Array(
            sequence(state: 0) { cursor -> Range<Int>? in
                guard cursor < count else { return nil }
                let end = max(cursor + 1, table.nextBreak[cursor])
                defer { cursor = end }
                return cursor..<end
            }
        )
    }
}
