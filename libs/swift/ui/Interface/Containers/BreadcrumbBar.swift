internal import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BreadcrumbItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public var systemImage: String? = nil
    public var siblings: [BreadcrumbOption<ID>] = []
}

@MemberwiseInit(.public) public struct BreadcrumbOption<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public var systemImage: String? = nil
}

public struct BreadcrumbMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var maximumCrumbs: Int

    public init(maximumCrumbs: Int = 12) { self.maximumCrumbs = max(2, maximumCrumbs) }

    func hiddenCounts(for count: Int) -> ClosedRange<Int> { max(0, count - max(2, maximumCrumbs))...max(0, count - 2) }
}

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
        ViewThatFits(in: .horizontal) { ForEach(metrics.hiddenCounts(for: items.count), id: \.self) { hidden in row(hiding: hidden) } }.accessibilityElement(children: .contain)
    }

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
                ForEach(hidden) { item in
                    Button {
                        onSelect(item.id)
                    } label: {
                        crumbLabel(item)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }.menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("\(hidden.count) more", bundle: .module))
            separator
        }.font(theme.typography.callout).foregroundStyle(.theme(.secondary))
    }

    private var separator: some View { Image(systemName: "chevron.forward").font(theme.typography.caption2).foregroundStyle(.theme(.muted)).accessibilityHidden(true) }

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

            isCurrent ? nil : separator
        }.font(isCurrent ? theme.typography.headline : theme.typography.callout).foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary).accessibilityAddTraits(
            isCurrent ? .isSelected : []
        ).help(Text(item.title))
    }

    private func crumbLabel(_ item: BreadcrumbItem<ID>) -> some View {
        HStack(spacing: theme.spacing.xxs) {
            item.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
            Text(item.title).lineLimit(1).truncationMode(.middle)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var breadcrumbMetrics: BreadcrumbMetrics = .standard }
