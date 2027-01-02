internal import Algorithms
public import Foundation
public import Interface
internal import MemberwiseInit
public import Privacy
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PermissionListStyle: Sendable {
    public enum Details: Sendable {
        case text
        case help
    }

    public var details: Details = .text
    public var symbols: [Permission.Status: SymbolSource] = [:]
    public var settingsTitle: LocalizedStringResource? = nil
    public var granted: AnyShapeStyle? = nil
    public var attention: AnyShapeStyle? = nil
}

public struct PermissionFeature: Identifiable, Sendable {
    public let id: String
    public let title: LocalizedStringResource
    public let reason: LocalizedStringResource?
    public let symbol: SymbolSource
    public let items: [PermissionList.Item]
    public let isOptional: Bool
    public let isUsed: @MainActor @Sendable () -> Bool

    public init(
        _ id: some RawRepresentable<String>, title: LocalizedStringResource, reason: LocalizedStringResource? = nil, symbol: SymbolSource, items: [PermissionList.Item], isOptional: Bool = false,
        isUsed: @escaping @MainActor @Sendable () -> Bool = { true }
    ) { (self.id, self.title, self.reason, self.symbol, self.items, self.isOptional, self.isUsed) = (id.rawValue, title, reason, symbol, items, isOptional, isUsed) }
}

public struct PermissionList: View {
    @MemberwiseInit(.public) public struct Item: Identifiable, Sendable {
        @Init(label: "_") public let permission: Permission
        @Init(default: nil) public let title: LocalizedStringResource?
        @Init(default: nil) public let reason: LocalizedStringResource?
        public let symbol: SymbolSource
        @Init(default: nil) public let prerequisite: Permission?

        public var id: Permission.ID { permission.id }
        var name: LocalizedStringResource { title ?? permission.title }
    }

    private let monitor: PermissionMonitor
    private let items: [Item]?
    private let animation: Motion.Timing

    public init(_ monitor: PermissionMonitor, items: [Item]? = nil, animation: Motion.Timing = .micro) { (self.monitor, self.items, self.animation) = (monitor, items, animation) }

    public var body: some View { ForEach((items ?? monitor.items).uniqued(on: \.id)) { item in Row(item: item, monitor: monitor, animation: animation) } }

    private struct Row: View {
        @Environment(\.permissionListStyle) private var style
        @Environment(\.prefersStackedText) private var prefersStackedText
        @Environment(\.theme) private var theme

        let item: Item
        let monitor: PermissionMonitor
        let animation: Motion.Timing

        var body: some View {
            let subject = item.name
            let access = monitor.entries[item.permission]?.access ?? PermissionAccess()
            let prerequisite = monitor.isReachable(item) ? nil : item.prerequisite
            let isStated = prerequisite == nil && !monitor.actions(for: item.permission).isEmpty
            let reason = style.details == .text && access.reading != .granted ? item.reason : nil
            let guidance = access.guidance(for: item.permission)
            let column = VStackLayout(alignment: .trailing, spacing: theme.spacing.xs)
            let layout = prefersStackedText ? AnyLayout(column) : AnyLayout(LayoutThatFits(in: .horizontal, HStackLayout(spacing: theme.spacing.sm), column))
            LabeledContent {
                layout {
                    if isStated { Text(access.title).foregroundStyle(theme.colors.secondary).accessibilityHidden(true) }
                    PermissionControl(item.permission, title: subject, monitor: monitor, prerequisite: item.prerequisite, animation: animation)
                }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: theme.spacing.xs) {
                        Text(subject).foregroundStyle(theme.colors.primary)
                        reason.map { reason in Text(reason) }
                        switch (prerequisite, guidance) {
                        case (let required?, _): Text("First allow \(required.title, format: .localized).", bundle: .module)
                        case (nil, let hint?) where hint.isUrgent || style.details == .text || isStated:
                            hint.text.textSelection(.enabled)
                            access.recovery.map { recovery in Text(recovery).textSelection(.enabled) }
                        case (nil, _): EmptyView()
                        }
                    }.foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Glyph(item.symbol).foregroundStyle((monitor.missing.contains { missing in missing.id == item.id } ? style.attention : nil) ?? AnyShapeStyle(theme.colors.secondary))
                }.accessibilityElement(children: .combine)
            }.accessibilityElement(children: .contain).help(item.reason.map { reason in Text(reason) } ?? Text(subject))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var permissionListStyle = PermissionListStyle() }
