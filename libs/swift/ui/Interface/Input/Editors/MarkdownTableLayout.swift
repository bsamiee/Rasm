internal import Algorithms
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MarkdownTableLayout: Layout {
    struct Cache {
        var widths: [CGFloat] = []
        var heights: [CGFloat] = []
    }

    let columns: Int
    let room: CGFloat
    let spacing: CGSize

    static func widths(least: [CGFloat], ideal: [CGFloat], room: CGFloat) -> [CGFloat] {
        let wanted = zip(least, ideal).map { least, ideal in max(least, ideal) }
        let (small, large) = (least.reduce(0) { sum, width in sum + width }, wanted.reduce(0) { sum, width in sum + width })
        let share = large > small ? min(max((room - small) / (large - small), 0), 1) : 1
        return zip(least, wanted).map { least, wanted in least + (wanted - least) * share }
    }

    func makeCache(subviews _: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let rows = rows(of: subviews)
        let least = subviews.prefix(columns).map { word in word.sizeThatFits(.unspecified).width }
        let ideal = (0..<columns).map { column in rows.map { row in row[column].sizeThatFits(.unspecified).width }.max() ?? 0 }
        let gaps = CGSize(width: spacing.width * CGFloat(columns - 1), height: spacing.height * CGFloat(max(0, rows.count - 1)))
        let widths = Self.widths(least: least, ideal: ideal, room: room - gaps.width)
        let heights = rows.map { row in zip(row, widths).map { cell, width in cell.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0 }
        cache = Cache(widths: widths, heights: heights)
        return CGSize(width: widths.reduce(gaps.width) { sum, width in sum + width }, height: heights.reduce(gaps.height) { sum, height in sum + height })
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let lefts = cache.widths.reductions(bounds.minX) { left, width in left + width + spacing.width }
        let tops = cache.heights.reductions(bounds.minY) { top, height in top + height + spacing.height }
        subviews.prefix(columns).forEach { word in word.place(at: bounds.origin, proposal: .zero) }
        subviews[columns].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + (cache.heights.first ?? 0) + spacing.height / 2), anchor: .leading, proposal: ProposedViewSize(width: bounds.width, height: nil))
        zip(rows(of: subviews), zip(tops, cache.heights)).forEach { row, line in
            zip(row, zip(lefts, cache.widths)).forEach { cell, column in
                cell.place(at: CGPoint(x: column.0, y: line.0), proposal: ProposedViewSize(width: column.1, height: line.1))
            }
        }
    }

    private func rows(of subviews: Subviews) -> [[LayoutSubview]] { Array(subviews.dropFirst(columns + 1)).chunks(ofCount: columns).map(Array.init) }
}
