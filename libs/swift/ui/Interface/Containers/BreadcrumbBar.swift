internal import Algorithms
internal import Darwin
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct BreadcrumbItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let systemImage: String?
    public let siblings: [BreadcrumbOption<ID>]

    public init(id: ID, title: LocalizedStringResource, systemImage: String? = nil, siblings: [BreadcrumbOption<ID>] = []) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.siblings = siblings
    }
}

public struct BreadcrumbOption<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let systemImage: String?

    public init(id: ID, title: LocalizedStringResource, systemImage: String? = nil) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
    }
}

public struct BreadcrumbMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var minimumCrumbWidth: CGFloat
    public var compressionExponent: Double

    public init(minimumCrumbWidth: CGFloat = 24, compressionExponent: Double = 5) {
        self.minimumCrumbWidth = minimumCrumbWidth.isFinite && minimumCrumbWidth >= 0 ? minimumCrumbWidth : 24
        self.compressionExponent = compressionExponent.isFinite && compressionExponent > 0 ? compressionExponent : 5
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var breadcrumbMetrics: BreadcrumbMetrics = .standard }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct BreadcrumbBar<ID: Hashable & Sendable>: View {
    private let items: [BreadcrumbItem<ID>]
    private let onSelect: @MainActor (ID) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.breadcrumbMetrics) private var metrics

    public init(_ items: [BreadcrumbItem<ID>], onSelect: @escaping @MainActor (ID) -> Void) {
        self.items = items
        self.onSelect = onSelect
    }

    public var body: some View {
        let lastID = items.last?.id

        BreadcrumbCompressionLayout(spacing: theme.spacing.xs, minimumCrumbWidth: metrics.minimumCrumbWidth, compressionExponent: metrics.compressionExponent) {
            ForEach(items) { item in crumbView(item, isCurrent: item.id == lastID) }
        }.accessibilityElement(children: .contain)
    }

    private func crumbView(_ item: BreadcrumbItem<ID>, isCurrent: Bool) -> some View {
        let siblings = item.siblings.contains { sibling in sibling.id == item.id } ? item.siblings : [BreadcrumbOption(id: item.id, title: item.title, systemImage: item.systemImage)] + item.siblings

        return HStack(spacing: theme.spacing.xs) {
            switch siblings.count {
            case 2...:
                Menu {
                    Picker(selection: Binding(get: { item.id }, set: onSelect)) {
                        ForEach(siblings) { option in
                            Group {
                                switch option.systemImage {
                                case let symbol?:
                                    Label {
                                        Text(option.title)
                                    } icon: {
                                        Image(systemName: symbol)
                                    }
                                case nil: Text(option.title)
                                }
                            }.tag(option.id)
                        }
                    } label: {
                        Text(item.title)
                    }
                } label: {
                    crumbLabel(item)
                }.menuStyle(.button).buttonStyle(.borderless)
            default:
                Button {
                    onSelect(item.id)
                } label: {
                    crumbLabel(item)
                }.buttonStyle(.plain)
            }

            isCurrent ? nil : Image(systemName: "chevron.forward").font(theme.typography.caption2).foregroundStyle(theme.colors.muted).accessibilityHidden(true)
        }.font(isCurrent ? theme.typography.headline : theme.typography.callout).foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary).accessibilityAddTraits(
            isCurrent ? .isSelected : [])
    }

    private func crumbLabel(_ item: BreadcrumbItem<ID>) -> some View {
        HStack(spacing: theme.spacing.xxs) {
            item.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
            Text(item.title).lineLimit(1).truncationMode(.middle)
        }
    }
}

private struct BreadcrumbCompressionLayout: Layout {
    let spacing: CGFloat
    let minimumCrumbWidth: CGFloat
    let compressionExponent: Double

    func makeCache(subviews: Subviews) -> [CGSize] { subviews.map { subview in subview.sizeThatFits(.unspecified) } }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache: inout [CGSize]) -> CGSize {
        let (widths, gap) = allocation(availableWidth: proposal.width, idealWidths: cache.map(\.width))
        let totalWidth: CGFloat = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * gap
        let maxHeight: CGFloat = cache.map(\.height).max() ?? 0
        return CGSize(width: totalWidth, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        let (widths, gap) = allocation(availableWidth: bounds.width, idealWidths: cache.map(\.width))
        let xPositions = widths.reductions(bounds.minX) { x, width in x + width + gap }
        zip(zip(subviews, widths), xPositions).forEach { child, x in
            child.0.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: child.1, height: bounds.height))
        }
    }

    private func allocation(availableWidth: CGFloat?, idealWidths: [CGFloat]) -> (widths: [CGFloat], gap: CGFloat) {
        switch (availableWidth, idealWidths.count) {
        case (let width?, 1...) where width.isFinite:
            let gaps = CGFloat(max(0, idealWidths.count - 1))
            let gap = gaps > 0 ? min(spacing, max(0, width) / gaps) : 0
            let budget = max(0, width - gaps * gap)
            let idealTotal = idealWidths.reduce(0, +)
            let widths = idealTotal > budget ? compress(idealWidths, budget: budget, idealTotal: idealTotal) : idealWidths
            return (widths, gap)
        default: return (idealWidths, spacing)
        }
    }

    private func compress(_ ideal: [CGFloat], budget: CGFloat, idealTotal: CGFloat) -> [CGFloat] {
        let scale = budget / idealTotal
        let compressed = ideal.enumerated().map { index, width in
            let progress = ideal.count > 1 ? Double(index) / Double(ideal.count - 1) : 1
            let weight = pow(Double(scale), compressionExponent * (1 - progress))
            return max(min(minimumCrumbWidth, width), width * CGFloat(weight))
        }
        let total = compressed.reduce(0, +)
        switch total {
        case ...budget: return zip(compressed, ideal).map { width, ideal in width + (ideal - width) * (budget - total) / (idealTotal - total) }
        default: return compressed.map { $0 * budget / total }
        }
    }
}
