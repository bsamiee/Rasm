internal import Algorithms
internal import AppKit
internal import Appearance
internal import Foundation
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
    @Environment(\.layoutDirection) private var layoutDirection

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
        HStack(spacing: theme.spacing.xs) {
            if item.siblings.count > 1 {
                BreadcrumbJumpButton(
                    selectedID: item.id,
                    options: item.siblings,
                    isCurrent: isCurrent,
                    onSelect: onSelect,
                )
            } else {
                Button {
                    onSelect(item.id)
                } label: {
                    HStack(spacing: theme.spacing.xxs) {
                        if let systemImage = item.systemImage {
                            Image(systemName: systemImage)
                                .accessibilityHidden(true)
                        }
                        Text(item.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(isCurrent ? theme.typography.headline : theme.typography.callout)
                    .foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }

            if !isCurrent {
                Image(systemName: layoutDirection == .rightToLeft ? "chevron.left" : "chevron.right")
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors.muted)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct BreadcrumbCompressionLayout: Layout {
    struct CacheData: Sendable {
        var idealSizes: [CGSize] = []
    }

    let spacing: CGFloat

    func makeCache(subviews: Subviews) -> CacheData {
        CacheData(idealSizes: subviews.map { subview in subview.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        cache.idealSizes = subviews.map { subview in subview.sizeThatFits(.unspecified) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        if cache.idealSizes.count != subviews.count {
            updateCache(&cache, subviews: subviews)
        }
        let widths = allocatedWidths(availableWidth: proposal.width, idealWidths: cache.idealSizes.map(\.width))
        let totalWidth = widths.reduce(0, +) + CGFloat(max(0, subviews.count - 1)) * spacing
        let height = cache.idealSizes.reduce(CGFloat.zero) { tallest, size in max(tallest, size.height) }
        return CGSize(width: totalWidth, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        guard !subviews.isEmpty else { return }
        if cache.idealSizes.count != subviews.count {
            updateCache(&cache, subviews: subviews)
        }
        let widths = allocatedWidths(availableWidth: proposal.width ?? bounds.width, idealWidths: cache.idealSizes.map(\.width))
        let xPositions = widths.reductions(bounds.minX) { currentX, width in currentX + width + spacing }
        for ((subview, width), currentX) in zip(zip(subviews, widths), xPositions) {
            let fitted = subview.sizeThatFits(ProposedViewSize(width: width, height: bounds.height))
            let yOffset = max(0, (bounds.height - fitted.height) * 0.5)
            subview.place(
                at: CGPoint(x: currentX, y: bounds.minY + yOffset),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: bounds.height),
            )
        }
    }

    private func allocatedWidths(availableWidth: CGFloat?, idealWidths: [CGFloat]) -> [CGFloat] {
        guard let availableWidth, availableWidth.isFinite, !idealWidths.isEmpty else { return idealWidths }
        let totalSpacing = CGFloat(max(0, idealWidths.count - 1)) * spacing
        let budget = max(0, availableWidth - totalSpacing)
        let idealTotal = idealWidths.reduce(0, +)
        guard idealTotal > budget, idealTotal > 0 else { return idealWidths }

        let count = idealWidths.count
        let scale = min(1, max(0, budget / idealTotal))
        let compressed: [CGFloat] = idealWidths.enumerated().map { index, width in
            let progress = count > 1 ? Double(index) / Double(count - 1) : 1.0
            let weight = pow(Double(scale), 5.0 * (1.0 - progress))
            return max(24, width * CGFloat(weight))
        }
        let compressedTotal = compressed.reduce(0, +)
        guard compressedTotal > budget, compressedTotal > 0 else { return compressed }
        let normalization = budget / compressedTotal
        return compressed.map { width in width * normalization }
    }
}

private struct BreadcrumbJumpButton<ID: Hashable & Sendable>: NSViewRepresentable {
    @MainActor
    final class Coordinator: NSObject {
        var options: [BreadcrumbOption<ID>]
        var onSelect: @MainActor (ID) -> Void

        init(options: [BreadcrumbOption<ID>], onSelect: @escaping @MainActor (ID) -> Void) {
            self.options = options
            self.onSelect = onSelect
        }

        @objc func selectionChanged(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard options.indices.contains(index) else { return }
            onSelect(options[index].id)
        }
    }

    let selectedID: ID
    let options: [BreadcrumbOption<ID>]
    let isCurrent: Bool
    let onSelect: @MainActor (ID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(options: options, onSelect: onSelect)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.isBordered = false
        button.controlSize = .small
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        sync(button, coordinator: context.coordinator)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        sync(button, coordinator: context.coordinator)
    }

    private func sync(_ button: NSPopUpButton, coordinator: Coordinator) {
        coordinator.options = options
        coordinator.onSelect = onSelect
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: isCurrent ? .semibold : .regular)
        button.removeAllItems()
        for option in options {
            button.addItem(withTitle: option.title)
        }
        if let selectedIndex = options.firstIndex(where: { option in option.id == selectedID }) {
            button.selectItem(at: selectedIndex)
        }
    }
}
