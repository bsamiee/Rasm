private import CasePathsCore
internal import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BreadcrumbItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public var icon: SymbolSource? = nil
    public var siblings: [BreadcrumbItem<ID>] = []
}

@MemberwiseInit(.public) public struct BreadcrumbMetrics: Hashable, Sendable {
    public var maximumCrumbs: Int = 12
    public var separatorSymbol: SystemSymbol = SystemSymbol("chevron.forward")
    public var overflowSymbol: SystemSymbol = SystemSymbol("ellipsis")
    public var currentRole: Typography.Role = .headline
    public var ancestorRole: Typography.Role = .callout
    public var truncation: Text.TruncationMode = .middle
    public var lineLimit: Int? = 1

    func hiddenCounts(for count: Int) -> ClosedRange<Int> { max(0, count - max(2, maximumCrumbs))...max(0, count - 2) }
}

@MemberwiseInit(.public) public struct BreadcrumbBar<ID: Hashable & Sendable>: View {
    @Init(.public, label: "_") private let items: [BreadcrumbItem<ID>]
    @Init(.public) private let onSelect: @MainActor (ID) -> Void

    @Init(.ignore) @Environment(\.theme) private var theme
    @Init(.ignore) @Environment(\.breadcrumbMetrics) private var metrics

    public var body: some View {
        ViewThatFits(in: .horizontal) { ForEach(metrics.hiddenCounts(for: items.count), id: \.self) { hidden in row(hiding: hidden) } }.accessibilityElement(children: .contain)
    }

    private var separator: some View { metrics.separatorSymbol.resolved.image.font(theme.typography.caption2).foregroundStyle(.theme(.muted)).accessibilityHidden(true) }

    private func row(hiding count: Int) -> some View {
        let lastID = items.last?.id
        return HStack(spacing: theme.spacing.xs) {
            ForEach(items.prefix(1)) { item in crumbView(item, isCurrent: item.id == lastID) }
            count > 0 ? overflow(items.dropFirst().prefix(count)) : nil
            ForEach(items.dropFirst(count + 1)) { item in crumbView(item, isCurrent: item.id == lastID) }
        }
    }

    private func overflow(_ hidden: ArraySlice<BreadcrumbItem<ID>>) -> some View {
        HStack(spacing: theme.spacing.xs) {
            Menu {
                ForEach(hidden) { item in button(item) }
            } label: {
                metrics.overflowSymbol.resolved.image.accessibilityHidden(true)
            }.menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("\(hidden.count) more", bundle: .module))
            separator
        }.textRole(metrics.ancestorRole).foregroundStyle(.theme(.secondary))
    }

    private func crumbView(_ item: BreadcrumbItem<ID>, isCurrent: Bool) -> some View {
        let siblings = item.siblings.contains { $0.id == item.id } ? item.siblings : [item] + item.siblings
        let (role, color, traits) = isCurrent ? (metrics.currentRole, theme.colors.primary, AccessibilityTraits.isSelected) : (metrics.ancestorRole, theme.colors.secondary, [])
        return HStack(spacing: theme.spacing.xs) {
            switch siblings.count {
            case 2...:
                Menu {
                    Picker(selection: Binding(get: { item.id }, set: onSelect)) {
                        ForEach(siblings) { option in Text(option.title).labeled(with: option.icon).tag(option.id) }
                    } label: {
                        Text(item.title)
                    }
                } label: {
                    Text(item.title).labeled(with: item.icon)
                }.menuStyle(.button).buttonStyle(.borderless)
            default: button(item).buttonStyle(.plain)
            }

            isCurrent ? nil : separator
        }.lineLimit(metrics.lineLimit).truncationMode(metrics.truncation).textRole(role).foregroundStyle(color).accessibilityAddTraits(traits).help(Text(item.title))
    }

    private func button(_ item: BreadcrumbItem<ID>) -> some View {
        Button {
            onSelect(item.id)
        } label: {
            Text(item.title).labeled(with: item.icon)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var breadcrumbMetrics = BreadcrumbMetrics() }
