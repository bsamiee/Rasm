internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum AlignedColumnSizing: Hashable, Sendable {
    case fit
    case flexible
}

private struct AlignedColumnIDKey: LayoutValueKey {
    static let defaultValue: Int? = nil
}

private struct AlignedColumnAlignmentKey: LayoutValueKey {
    static let defaultValue: HorizontalAlignment = .leading
}

private struct AlignedColumnSizingKey: LayoutValueKey {
    static let defaultValue: AlignedColumnSizing = .fit
}

private struct AlignedColumnWidthPreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] { [:] }

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { current, incoming in max(current, incoming) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class AlignedColumnMetrics {
    public private(set) var widths: [Int: CGFloat] = [:]

    public init() {}

    func update(with measured: [Int: CGFloat]) {
        guard measured != widths else { return }
        widths = measured
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func alignedColumn(
        _ column: Int,
        alignment: HorizontalAlignment = .leading,
        sizing: AlignedColumnSizing = .fit,
    ) -> some View {
        layoutValue(key: AlignedColumnIDKey.self, value: column)
            .layoutValue(key: AlignedColumnAlignmentKey.self, value: alignment)
            .layoutValue(key: AlignedColumnSizingKey.self, value: sizing)
            .modifier(AlignedColumnWidthReporter(column: column, alignment: alignment))
    }

    public func alignedColumnGroup() -> some View {
        modifier(AlignedColumnGroupModifier())
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct AlignedColumnLayout: Layout {
    // --- [CACHE]

    public struct CacheData: Sendable {
        var idealWidths: [CGFloat] = []
        var flexibleColumns: [Bool] = []
    }

    // --- [CONFIGURATION]

    public let columns: Int
    public let horizontalSpacing: CGFloat
    public let verticalSpacing: CGFloat
    public let verticalAlignment: VerticalAlignment

    public init(
        columns: Int = 2,
        horizontalSpacing: CGFloat = 12,
        verticalSpacing: CGFloat = 8,
        verticalAlignment: VerticalAlignment = .center,
    ) {
        self.columns = max(1, columns)
        self.horizontalSpacing = horizontalSpacing.isFinite ? max(0, horizontalSpacing) : 12
        self.verticalSpacing = verticalSpacing.isFinite ? max(0, verticalSpacing) : 8
        self.verticalAlignment = verticalAlignment
    }

    // --- [LAYOUT]

    public func makeCache(subviews: Subviews) -> CacheData {
        computeCache(subviews: subviews)
    }

    public func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        cache = computeCache(subviews: subviews)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let rows = partitionRows(subviews: subviews)
        let widths = resolvedWidths(for: proposal.width, subviews: subviews, cache: &cache)
        let totalWidth = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * horizontalSpacing
        let totalHeight = rows.enumerated().reduce(CGFloat.zero) { sum, entry in
            let height = rowHeight(for: entry.element, widths: widths)
            let gap = entry.offset > 0 ? verticalSpacing : 0
            return sum + gap + height
        }
        return CGSize(width: totalWidth, height: totalHeight)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        guard !subviews.isEmpty else { return }
        let rows = partitionRows(subviews: subviews)
        let widths = resolvedWidths(for: proposal.width ?? bounds.width, subviews: subviews, cache: &cache)
        let xPositions = widths.reductions(bounds.minX) { currentX, width in currentX + width + horizontalSpacing }
        let rowHeights = rows.map { row in rowHeight(for: row, widths: widths) }
        let yPositions = rowHeights.reductions(bounds.minY) { currentY, height in currentY + height + verticalSpacing }

        for ((row, currentY), height) in zip(zip(rows, yPositions), rowHeights) {
            for ((subview, currentX), columnWidth) in zip(zip(row, xPositions), widths) {
                let alignment = subview[AlignedColumnAlignmentKey.self]
                let fitted = subview.sizeThatFits(ProposedViewSize(width: columnWidth, height: height))
                let xOffset: CGFloat =
                    switch alignment {
                        case .trailing: max(0, columnWidth - fitted.width)
                        case .center: max(0, (columnWidth - fitted.width) * 0.5)
                        default: 0
                    }
                let yOffset: CGFloat =
                    switch verticalAlignment {
                        case .top: 0
                        case .bottom: max(0, height - fitted.height)
                        default: max(0, (height - fitted.height) * 0.5)
                    }
                subview.place(
                    at: CGPoint(x: currentX + xOffset, y: currentY + yOffset),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: columnWidth, height: height),
                )
            }
        }
    }

    // --- [SOLVER]

    private func computeCache(subviews: Subviews) -> CacheData {
        let initial = (
            widths: Array(repeating: CGFloat.zero, count: columns),
            flexible: Array(repeating: false, count: columns),
        )
        let measured = subviews.enumerated().reduce(into: initial) { acc, entry in
            let (index, subview) = entry
            let explicit = subview[AlignedColumnIDKey.self]
            let column = explicit.flatMap { id in (0..<columns).contains(id) ? id : nil } ?? (index % columns)
            acc.widths[column] = max(acc.widths[column], subview.sizeThatFits(.unspecified).width)
            if subview[AlignedColumnSizingKey.self] == .flexible {
                acc.flexible[column] = true
            }
        }
        return CacheData(idealWidths: measured.widths, flexibleColumns: measured.flexible)
    }

    private func resolvedWidths(for proposedWidth: CGFloat?, subviews: Subviews, cache: inout CacheData) -> [CGFloat] {
        if cache.idealWidths.count != columns, !subviews.isEmpty {
            cache = computeCache(subviews: subviews)
        }
        let base = cache.idealWidths
        guard let proposedWidth, proposedWidth.isFinite else { return base }
        let spacingTotal = CGFloat(max(0, columns - 1)) * horizontalSpacing
        let available = max(0, proposedWidth - spacingTotal)
        let currentTotal = base.reduce(0, +)
        if currentTotal > available, currentTotal > 0 {
            let scale = available / currentTotal
            return base.map { width in width * scale }
        }
        guard currentTotal < available else { return base }
        let slack = available - currentTotal
        let flexIndices = cache.flexibleColumns.enumerated().compactMap { index, isFlexible in isFlexible ? index : nil }
        let targets = flexIndices.isEmpty ? [columns - 1] : flexIndices
        let share = slack / CGFloat(targets.count)
        let targetSet = Set(targets)
        return base.enumerated().map { index, width in
            targetSet.contains(index) ? width + share : width
        }
    }

    private func partitionRows(subviews: Subviews) -> [[LayoutSubview]] {
        guard !subviews.isEmpty else { return [] }
        return subviews.chunks(ofCount: columns).map(Array.init)
    }

    private func rowHeight(for row: [LayoutSubview], widths: [CGFloat]) -> CGFloat {
        row.enumerated().reduce(CGFloat.zero) { tallest, entry in
            let width = entry.offset < widths.count ? widths[entry.offset] : nil
            let size = entry.element.sizeThatFits(ProposedViewSize(width: width, height: nil))
            return max(tallest, size.height)
        }
    }
}

private struct AlignedColumnGroupModifier: ViewModifier {
    @State private var metrics = AlignedColumnMetrics()

    func body(content: Content) -> some View {
        content
            .environment(metrics)
            .onPreferenceChange(AlignedColumnWidthPreferenceKey.self) { measured in
                metrics.update(with: measured)
            }
    }
}

private struct AlignedColumnWidthReporter: ViewModifier {
    let column: Int
    let alignment: HorizontalAlignment

    @Environment(AlignedColumnMetrics.self) private var metrics: AlignedColumnMetrics?
    @State private var measuredWidth: CGFloat = 0

    private var frameAlignment: Alignment {
        switch alignment {
            case .trailing: .trailing
            case .center: .center
            default: .leading
        }
    }

    func body(content: Content) -> some View {
        let resolvedWidth = metrics?.widths[column]
        content
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                if width.isFinite, width >= 0 { measuredWidth = width }
            }
            .preference(
                key: AlignedColumnWidthPreferenceKey.self,
                value: metrics == nil || measuredWidth <= 0 ? [:] : [column: measuredWidth],
            )
            .frame(minWidth: resolvedWidth, alignment: frameAlignment)
    }
}
