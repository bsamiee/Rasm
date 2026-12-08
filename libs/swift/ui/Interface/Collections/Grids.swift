public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FlowLayout: Layout {
    // --- [CONFIGURATION]
    private let rowAnchor: UnitPoint
    private let spacing: CGFloat
    private let lineSpacing: CGFloat
    private let equalTracks: Bool

    public init(
        alignment rowAnchor: UnitPoint = .leading,
        spacing: CGFloat = 6,
        lineSpacing: CGFloat? = nil,
        equalTracks: Bool = false,
    ) {
        let rowGap = lineSpacing ?? spacing
        self.rowAnchor = rowAnchor
        self.spacing = spacing.isFinite ? max(0, spacing) : 0
        self.lineSpacing = rowGap.isFinite ? max(0, rowGap) : 0
        self.equalTracks = equalTracks
    }

    // --- [MEASUREMENT]
    fileprivate struct Item {
        let index: Int
        let proposal: ProposedViewSize
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }

    fileprivate struct Line {
        var items: [Item] = []
        var width: CGFloat = 0
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var height: CGFloat { ascent + descent }

        mutating func append(_ item: Item, spacing: CGFloat) {
            width += item.width + (items.isEmpty ? 0 : spacing)
            items.append(item)
            ascent = max(ascent, item.ascent)
            descent = max(descent, item.descent)
        }
    }

    public struct Cache: ~Sendable {
        fileprivate let ideals: [ViewDimensions]
        fileprivate var arrangement: (limit: CGFloat, lines: [Line])?
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache(ideals: subviews.map { subview in subview.dimensions(in: .unspecified) })
    }

    private func lines(for subviews: Subviews, width: CGFloat?, cache: inout Cache) -> [Line] {
        let limit = width.flatMap { width in width.isFinite ? max(0, width) : nil } ?? .infinity
        if let arrangement = cache.arrangement, arrangement.limit == limit { return arrangement.lines }

        let trackWidth = equalTracks ? min(cache.ideals.lazy.map(\.width).max() ?? 0, limit) : nil
        var lines: [Line] = []
        var line = Line()
        for (index, ideal) in zip(subviews.indices, cache.ideals) {
            let width = trackWidth ?? (ideal.width > limit ? limit : nil)
            let proposal = ProposedViewSize(width: width, height: nil)
            let dimensions = width == nil ? ideal : subviews[index].dimensions(in: proposal)
            let ascent = dimensions[.firstTextBaseline]
            let item = Item(
                index: index,
                proposal: proposal,
                width: max(dimensions.width, trackWidth ?? 0),
                ascent: ascent,
                descent: dimensions.height - ascent,
            )
            if !line.items.isEmpty, line.width + (item.width + spacing) > limit {
                lines.append(line)
                line = Line()
            }
            line.append(item, spacing: spacing)
        }
        if !line.items.isEmpty { lines.append(line) }
        cache.arrangement = (limit, lines)
        return lines
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let lines = lines(for: subviews, width: proposal.width, cache: &cache)
        let width = lines.lazy.map(\.width).max() ?? 0
        let height = lines.reduce(CGFloat.zero) { height, line in height + line.height }
        let gaps = CGFloat(max(0, lines.count - 1)) * lineSpacing
        return CGSize(width: width, height: height + gaps)
    }

    // --- [PLACEMENT]
    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let lines = lines(for: subviews, width: proposal.width, cache: &cache)
        let gridWidth = equalTracks ? lines.lazy.map(\.width).max() : nil
        var y = bounds.minY
        for line in lines {
            let slack = bounds.width - (gridWidth ?? line.width)
            var x = bounds.minX + slack * rowAnchor.x
            for item in line.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + line.ascent - item.ascent),
                    proposal: item.proposal,
                )
                x += item.width + spacing
            }
            y += line.height + lineSpacing
        }
    }
}
