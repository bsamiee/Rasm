internal import Algorithms
internal import Appearance
internal import Darwin
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct BreadcrumbItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: String
    public let systemImage: String?
    public let siblings: [BreadcrumbOption<ID>]

    public init(
        id: ID,
        title: String,
        systemImage: String? = nil,
        siblings: [BreadcrumbOption<ID>] = [],
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.siblings = siblings
    }
}

public struct BreadcrumbOption<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: String
    public let systemImage: String?

    public init(id: ID, title: String, systemImage: String? = nil) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct BreadcrumbBar<ID: Hashable & Sendable>: View {
    private let items: [BreadcrumbItem<ID>]
    private let onSelect: @MainActor (ID) -> Void

    @Environment(\.theme) private var theme

    public init(
        _ items: [BreadcrumbItem<ID>],
        onSelect: @escaping @MainActor (ID) -> Void,
    ) {
        self.items = items
        self.onSelect = onSelect
    }

    public var body: some View {
        let lastID = items.last?.id

        BreadcrumbCompressionLayout(spacing: theme.spacing.xs) {
            ForEach(items) { item in
                crumbView(item, isCurrent: item.id == lastID)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func crumbView(_ item: BreadcrumbItem<ID>, isCurrent: Bool) -> some View {
        let siblings =
            item.siblings.contains { sibling in sibling.id == item.id }
            ? item.siblings
            : [BreadcrumbOption(id: item.id, title: item.title, systemImage: item.systemImage)] + item.siblings

        return HStack(spacing: theme.spacing.xs) {
            if siblings.count > 1 {
                Menu {
                    Picker(selection: Binding(get: { item.id }, set: onSelect)) {
                        ForEach(siblings) { option in
                            Group {
                                if let symbol = option.systemImage {
                                    Label(option.title, systemImage: symbol)
                                } else {
                                    Text(option.title)
                                }
                            }
                            .tag(option.id)
                        }
                    } label: {
                        Text(item.title)
                    }
                } label: {
                    crumbLabel(item)
                }
                .menuStyle(.borderlessButton)
            } else {
                Button {
                    onSelect(item.id)
                } label: {
                    crumbLabel(item)
                }
                .buttonStyle(.plain)
            }

            if !isCurrent {
                Image(systemName: "chevron.forward")
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors.muted)
                    .accessibilityHidden(true)
            }
        }
        .font(isCurrent ? theme.typography.headline : theme.typography.callout)
        .foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func crumbLabel(_ item: BreadcrumbItem<ID>) -> some View {
        HStack(spacing: theme.spacing.xxs) {
            if let systemImage = item.systemImage {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            Text(item.title)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct BreadcrumbCompressionLayout: Layout {
    let spacing: CGFloat

    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { subview in subview.sizeThatFits(.unspecified) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache: inout [CGSize]) -> CGSize {
        let (widths, gap) = allocation(availableWidth: proposal.width, idealWidths: cache.map(\.width))
        let totalWidth: CGFloat = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * gap
        let maxHeight: CGFloat = cache.map(\.height).max() ?? 0
        return CGSize(width: totalWidth, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        let (widths, gap) = allocation(availableWidth: bounds.width, idealWidths: cache.map(\.width))
        let xPositions = widths.reductions(bounds.minX) { x, width in x + width + gap }
        for ((subview, width), x) in zip(zip(subviews, widths), xPositions) {
            subview.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: width, height: bounds.height),
            )
        }
    }

    private func allocation(availableWidth: CGFloat?, idealWidths: [CGFloat]) -> (widths: [CGFloat], gap: CGFloat) {
        guard let availableWidth, availableWidth.isFinite, !idealWidths.isEmpty else { return (idealWidths, spacing) }
        let gaps = CGFloat(max(0, idealWidths.count - 1))
        let gap = gaps > 0 ? min(spacing, max(0, availableWidth) / gaps) : 0
        let budget = max(0, availableWidth - gaps * gap)
        let idealTotal = idealWidths.reduce(0, +)
        guard idealTotal > budget, idealTotal > 0 else { return (idealWidths, gap) }

        let count = idealWidths.count
        let scale = min(1, max(0, budget / idealTotal))
        let compressed: [CGFloat] = idealWidths.enumerated().map { index, width in
            let progress = count > 1 ? Double(index) / Double(count - 1) : 1.0
            let weight = pow(Double(scale), 5.0 * (1.0 - progress))
            return max(min(24, width), width * CGFloat(weight))
        }
        let compressedTotal = compressed.reduce(0, +)
        let widths =
            if compressedTotal > budget {
                compressed.map { $0 * budget / compressedTotal }
            } else {
                zip(compressed, idealWidths).map { width, ideal in
                    width + (ideal - width) * (budget - compressedTotal) / (idealTotal - compressedTotal)
                }
            }
        return (widths, gap)
    }
}
