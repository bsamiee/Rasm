internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FlowLineBreaking: Hashable, CaseIterable, Sendable {
    case greedy
    case balanced
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FlowLayout: Layout {
    // --- [CACHE]

    public struct CacheData: Sendable {
        var sizes: [CGSize] = []
        var horizontalSpacings: [CGFloat] = []
        var verticalSpacings: [CGFloat] = []
        var lastProposal = CGSize(width: -1, height: -1)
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
        arrange(proposal: proposal, subviews: subviews, cache: &cache).size
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        let resolvedProposal = ProposedViewSize(
            width: proposal.width ?? bounds.width,
            height: proposal.height ?? bounds.height,
        )
        let result = arrange(proposal: resolvedProposal, subviews: subviews, cache: &cache)
        for (subview, frame) in zip(subviews, result.placements) {
            let origin = CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY)
            subview.place(
                at: origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height),
            )
        }
    }

    // --- [MEASUREMENT]

    private func measureCache(subviews: Subviews) -> CacheData {
        let count = subviews.count
        guard count > 0 else { return CacheData() }
        let sizes = subviews.map { subview in subview.sizeThatFits(.unspecified) }
        let horizontalSpacings: [CGFloat] = (0..<max(0, count - 1)).map { index in
            spacing ?? subviews[index].spacing.distance(to: subviews[index + 1].spacing, along: .horizontal)
        }
        let verticalSpacings: [CGFloat] = (0..<max(0, count - 1)).map { index in
            lineSpacing ?? subviews[index].spacing.distance(to: subviews[index + 1].spacing, along: .vertical)
        }
        return CacheData(
            sizes: sizes,
            horizontalSpacings: horizontalSpacings,
            verticalSpacings: verticalSpacings,
        )
    }

    private func arrange(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData,
    ) -> (size: CGSize, placements: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        let maxWidth = proposal.width.map { width in width.isFinite ? max(0, width) : .infinity } ?? .infinity
        let cacheKey = CGSize(
            width: maxWidth.isFinite ? maxWidth : -2,
            height: proposal.height.flatMap { value in value.isFinite ? value : nil } ?? -2,
        )
        if cache.lastProposal == cacheKey, cache.placements.count == subviews.count {
            return (cache.measuredSize, cache.placements)
        }
        if cache.sizes.count != subviews.count {
            cache = measureCache(subviews: subviews)
        }

        let itemSizes: [CGSize] = subviews.enumerated().map { index, subview in
            let cached = cache.sizes[index]
            guard maxWidth.isFinite, cached.width > maxWidth else { return cached }
            return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        }
        let ranges =
            switch (lineBreaking, maxWidth.isFinite) {
                case (.balanced, true):
                    balancedLineRanges(sizes: itemSizes, gaps: cache.horizontalSpacings, maxWidth: maxWidth)
                case (.greedy, _), (.balanced, false):
                    greedyLineRanges(sizes: itemSizes, gaps: cache.horizontalSpacings, maxWidth: maxWidth)
            }

        let rows = ranges.map { range -> (range: Range<Int>, width: CGFloat, height: CGFloat) in
            let width = rowWidth(for: range, sizes: itemSizes, gaps: cache.horizontalSpacings)
            let height = range.reduce(CGFloat.zero) { tallest, index in max(tallest, itemSizes[index].height) }
            return (range, width, height)
        }
        let widestRow = rows.reduce(CGFloat.zero) { widest, row in max(widest, row.width) }
        let containerWidth = proposal.width.flatMap { width in width.isFinite ? width : nil } ?? widestRow

        let verticalGaps: [CGFloat] = (0..<max(0, rows.count - 1)).map { rowIndex in
            let boundary = rows[rowIndex].range.upperBound - 1
            return boundary < cache.verticalSpacings.count ? cache.verticalSpacings[boundary] : (lineSpacing ?? 8)
        }
        let totalHeight = rows.reduce(CGFloat.zero) { sum, row in sum + row.height } + verticalGaps.reduce(CGFloat.zero, +)

        let rowYPositions = zip(rows, verticalGaps + [0]).reductions(CGFloat.zero) { currentY, entry in
            currentY + entry.0.height + entry.1
        }
        let frames = zip(rows, rowYPositions).reduce(
            into: Array(repeating: CGRect.zero, count: subviews.count)
        ) { frames, entry in
            let (row, rowY) = entry
            let freeSpace = max(0, containerWidth - row.width)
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
            for (itemIndex, itemX) in zip(row.range, xPositions) {
                let size = itemSizes[itemIndex]
                let yInset: CGFloat =
                    switch verticalAlignment {
                        case .top: 0
                        case .center: (row.height - size.height) * 0.5
                        case .bottom: row.height - size.height
                        default: (row.height - size.height) * 0.5
                    }
                frames[itemIndex] = CGRect(x: itemX, y: rowY + yInset, width: size.width, height: size.height)
            }
        }

        let totalSize = CGSize(width: max(0, widestRow), height: max(0, totalHeight))
        cache.lastProposal = cacheKey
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
        func widthOf(_ start: Int, _ end: Int) -> CGFloat {
            (prefixWidths[end] - prefixWidths[start]) + (end - start > 1 ? prefixGaps[end - 1] - prefixGaps[start] : 0)
        }

        let initialCosts = Array(repeating: CGFloat.infinity, count: count) + [0]
        let table = (0..<count).reversed().reduce(
            into: (cost: initialCosts, nextBreak: Array(repeating: count, count: count))
        ) { dp, start in
            let best: (cost: CGFloat, end: Int) = ((start + 1)...count).reduce((CGFloat.infinity, start + 1)) { current, end in
                let lineWidth = widthOf(start, end)
                guard end == start + 1 || lineWidth <= maxWidth else { return current }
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
