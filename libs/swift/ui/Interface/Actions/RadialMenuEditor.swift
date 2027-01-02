private import Color
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RadialMenuEntry: Codable, Equatable, Sendable {
    static var empty: Self { get }
    var children: [RadialMenuSlot<Self>]? { get set }
}

@MemberwiseInit(.public) public struct RadialMenuSlot<Content: RadialMenuEntry>: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var content: Content
}

extension Outline {
    public func radialItems<Content: RadialMenuEntry>(_ behavior: (Content) -> (enabled: Bool, acceptsOnClick: Bool)) -> [RadialItem<UUID>?] where Item == RadialMenuSlot<Content> {
        func item(_ slot: Item) -> RadialItem<UUID> {
            let (enabled, click) = behavior(slot.content)
            return RadialItem(slot.id, isEnabled: enabled && slot.content != .empty, acceptsOnClick: click, children: slot.content.children?.map(item))
        }
        return children(of: nil).map { self[$0].map { item($0.item) } }
    }
}

public struct RadialMenuSlots<Content: RadialMenuEntry, Scope: Hashable & Codable & Sendable>: Codable, Equatable, Sendable {
    public var center: Double
    public var slots: IdentifiedArrayOf<RadialMenuSlot<Content>>
    public private(set) var overrides: [Scope: [UUID: Content]] = [:]

    public init(_ entries: [Content], center: Double = Theme.system.radialMenu.metrics.deadzoneRadius) {
        self.center = center
        slots = IdentifiedArray(uniqueElements: entries.map { RadialMenuSlot(content: $0) })
    }

    public func resolved(for scope: Scope?) -> [RadialMenuSlot<Content>] {
        let overlay = scope.flatMap { overrides[$0] } ?? [:]
        return overlay.isEmpty ? slots.elements : slots.map { RadialMenuSlot(id: $0.id, content: overlay[$0.id] ?? $0.content) }
    }

    public func outline(in scope: Scope?) -> Outline<RadialMenuSlot<Content>> { Outline(resolved(for: scope), children: \.content.children) }

    public func isInherited(_ id: UUID, in scope: Scope?) -> Bool { scope.map { overrides[$0]?[id] == nil } ?? false }

    public subscript(slot id: UUID, in scope: Scope?) -> Content? {
        get { slots[id: id].map { slot in scope.flatMap { overrides[$0]?[id] } ?? slot.content } ?? outline(in: scope)[id]?.item.content }
        set {
            switch slots[id: id] {
            case .some: assign(newValue, to: id, in: scope)
            case nil:
                let tree = outline(in: scope)
                var root = tree.ancestors(of: id).reversed().first.flatMap { tree[$0]?.item }
                let replacement = RadialMenuSlot(id: id, content: newValue ?? .empty)
                let children = root?.content.children?.replacing(id, with: [replacement], children: \.content.children)
                root?.content.children = children
                assign(root?.content, to: root?.id ?? id, in: scope)
            }
        }
    }

    private mutating func assign(_ content: Content?, to id: UUID, in scope: Scope?) {
        switch scope {
        case let scope?:
            overrides[scope, default: [:]][id] = content
            overrides[scope] = overrides[scope]?.isEmpty == true ? nil : overrides[scope]
        case nil: slots[id: id]?.content = content ?? .empty
        }
    }

    public mutating func assign(_ entries: some Sequence<Content>, in scope: Scope?) { zip(slots.ids, entries).forEach { id, entry in assign(entry, to: id, in: scope) } }
}

public struct RadialMenuEditor<Content: RadialMenuEntry, Scope: Hashable & Codable & Sendable, Header: View, Center: View, Slot: View, Accessory: View, Fields: View, Catalog: View>: View {
    @Binding private var menu: RadialMenuSlots<Content, Scope>
    @Binding private var selection: UUID?
    private let scope: Scope?
    private let presentation: RadialMenuStyle.Presentation
    private let row: RowMetrics?
    private let resetTitle: Text
    private let header: Header
    private let center: Center
    private let label: (Content) -> (title: String, symbol: String)
    private let decorate: (RadialMenuSlot<Content>, Button<Label<Text, Image>>) -> Slot
    private let accessory: (RadialMenuSlot<Content>) -> Accessory
    private let fields: (Binding<Content>) -> Fields
    private let catalog: (UUID) -> Catalog
    @Environment(\.theme) private var theme

    public init(
        _ menu: Binding<RadialMenuSlots<Content, Scope>>, in scope: Scope?, selection: Binding<UUID?>, presentation: RadialMenuStyle.Presentation = .editor, row: RowMetrics? = nil, resetTitle: Text,
        label: @escaping (Content) -> (title: String, symbol: String), @ContentBuilder header: () -> Header, @ContentBuilder center: () -> Center,
        @ContentBuilder slot: @escaping (RadialMenuSlot<Content>, Button<Label<Text, Image>>) -> Slot, @ContentBuilder accessory: @escaping (RadialMenuSlot<Content>) -> Accessory,
        @ContentBuilder fields: @escaping (Binding<Content>) -> Fields, @ContentBuilder catalog: @escaping (UUID) -> Catalog
    ) {
        (_menu, _selection, self.scope, self.presentation, self.row, self.resetTitle) = (menu, selection, scope, presentation, row, resetTitle)
        (self.header, self.center, self.label, decorate, self.accessory, self.fields, self.catalog) = (header(), center(), label, slot, accessory, fields, catalog)
    }

    public var body: some View {
        let tree = menu.outline(in: scope)
        let slots = tree.children(of: nil).compactMap { tree[$0]?.item }
        let selected = selection.flatMap { tree[$0] } ?? tree.rows.first
        let path = selected.map { Array(tree.ancestors(of: $0.id).reversed()) + [$0.id] } ?? []
        let diagram = RadialMenuContent(presentation) {
            ForEach(slots) { slot in
                let active = slot.id == path.first
                button(slot, selected: active, showsIndicator: false).labelStyle(.radialSlot(isSelected: active, isEmpty: slot.content == .empty)).reorderItem(slot.id).zIndex(active ? 1 : 0)
            }.reorderable()
        } center: {
            center
        }.reorders($menu.slots, id: \.id).padding(.vertical, theme.spacing.lg).frame(maxWidth: .infinity)

        switch presentation {
        case .preview:
            PanelSection {
                header.modifier(theme.menu.row)
                diagram
                ForEach(slots) { slot in slotRow(slot, selected: path.first) { accessory(slot) } }
            }
        case .editor, .pointer:
            HStack(alignment: .top, spacing: theme.spacing.md) {
                ScrollView {
                    VStack(spacing: theme.spacing.section) {
                        header.frame(maxWidth: .infinity, alignment: .leading)
                        diagram
                        PanelSection {
                            let crumbs = path.compactMap { tree[$0]?.item }.map { slot in
                                let name = label(slot.content)
                                return BreadcrumbItem(id: slot.id, title: "\(name.title)", icon: .system(name.symbol))
                            }
                            path.count > 1 ? BreadcrumbBar(crumbs) { selection = $0 } : nil
                            selected.flatMap { row in Binding($menu[dynamicMember: \.[slot: row.id, in: scope]]) }.map(fields)
                            selected.flatMap { row in row.isBranch ? row.id : row.parent }.map { parent in
                                submenu(parent, children: tree.children(of: parent).compactMap { tree[$0]?.item }, selected: selected?.id)
                            }
                        }
                    }
                }.focusSection()
                Divider()
                selected.map { catalog($0.id).focusSection() }
            }
        }
    }

    private func slotRow(_ slot: RadialMenuSlot<Content>, selected: UUID?, nested: Bool = false, @ContentBuilder trailing: () -> some View) -> some View {
        HStack {
            button(slot, selected: slot.id == selected, showsIndicator: true, nested: nested)
            trailing()
        }.hoverScope().modifier(row ?? theme.menu.row).background { slot.id == selected ? Rectangle().fill(.theme(.selected)) : nil }
    }

    private func button(_ slot: RadialMenuSlot<Content>, selected: Bool, showsIndicator: Bool, nested: Bool = false) -> some View {
        let inherited = !nested && menu.isInherited(slot.id, in: scope)
        let overridden = !nested && scope != nil && !inherited
        let name = label(slot.content)
        let button = Button(name.title, systemImage: name.symbol) { selection = slot.id }
        let reset: () -> Void = { menu[slot: slot.id, in: scope] = nil }
        return decorate(slot, button).buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).fontWeight(overridden ? .semibold : .regular).padding(
            .leading, overridden && showsIndicator ? theme.spacing.md : 0
        ).frame(maxWidth: showsIndicator ? .infinity : nil, alignment: .leading).inheritedValue(
            inherited, showsIndicator: overridden && showsIndicator, resetTitle: resetTitle, reset: overridden ? reset : nil)
    }

    private func submenu(_ parent: UUID, children: [RadialMenuSlot<Content>], selected: UUID?) -> some View {
        let slots = Binding(get: { children }, set: { menu[slot: parent, in: scope]?.children = $0 })
        let arrange = LocalizedStringResource("Arrange slot", bundle: .module)
        let remove = LocalizedStringResource("Remove slot", bundle: .module)
        let symbols = theme.radialMenu
        return VStack(spacing: 0) {
            ForEach(children) { slot in
                slotRow(slot, selected: selected, nested: true) {
                    Menu(arrange, systemImage: symbols.arrangeSymbol.name) {
                        ReorderButtons(slot.id)
                        Button(remove, systemImage: symbols.removeSymbol.name, role: .destructive) {
                            slots.wrappedValue = children.filter { $0.id != slot.id }
                            selection = parent
                        }
                    }.menuStyle(.accessory()).shownOnHover()
                }.reorderItem(slot.id)
            }.reorderable()
            Button(LocalizedStringResource("Add slot", bundle: .module), systemImage: symbols.addSymbol.name) {
                let slot = RadialMenuSlot<Content>(content: .empty)
                slots.wrappedValue = children + [slot]
                selection = slot.id
            }.buttonStyle(.menuRow(dismissesPanel: false))
        }.reorders(slots, id: \.id)
    }
}
