internal import Algorithms
internal import Color
public import Foundation
internal import Keyboard
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private struct TabCloseOverlay<Close: View>: ViewModifier {
    let isEngaged: Bool
    let close: Close?

    @Environment(\.workbenchMetrics.tab.closeVisibility) private var visibility
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let isShown = visibility == .always || isEngaged || isHovered
        content.overlay(alignment: .trailing) { close.opacity(isShown ? 1 : 0).allowsHitTesting(isShown) }.onHoverIntent { isHovered = $0 }
    }
}

public struct TabbedWorkbench<Pane: Hashable & Sendable, Document: Hashable & Sendable, Content: View>: View {
    private struct Target: Hashable, Sendable {
        let pane: Pane
        let occurrence: WorkbenchWindow<WorkbenchTab<Document>.ID, Document>.Occurrence?
    }

    private enum TabControlFocus: Hashable {
        case tab(WorkbenchTab<Document>.ID)
        case close(WorkbenchTab<Document>.ID)

        var id: WorkbenchTab<Document>.ID {
            switch self {
            case .tab(let id), .close(let id): id
            }
        }
    }

    @Binding private var layout: WorkbenchTabLayout<Pane, Document>
    private let title: (Pane) -> LocalizedStringResource
    private let newPane: (@MainActor () -> Pane)?
    private let content: @MainActor (WorkbenchTab<Document>) -> Content
    private var permitsSplit: @MainActor (Pane, Edge) -> Bool = { _, _ in true }
    private var openTab: (@MainActor (Pane) -> Void)?

    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics.tab) private var metrics
    @State private var window = WorkbenchWindow<WorkbenchTab<Document>.ID, Document>()
    @State private var mounts = WorkbenchTabMounts<WorkbenchTab<Document>.ID, Document>()
    @State private var drag = SplitDrag()
    @State private var history: History<WorkbenchTabLayout<Pane, Document>.Arrangement>
    @FocusState private var focusedTabControl: TabControlFocus?

    public init(
        _ layout: Binding<WorkbenchTabLayout<Pane, Document>>, paneTitle: @escaping (Pane) -> LocalizedStringResource, newPane: (@MainActor () -> Pane)? = nil, historyDepth: Int = 64,
        @ContentBuilder content: @escaping @MainActor (WorkbenchTab<Document>) -> Content
    ) {
        _layout = layout
        _history = State(initialValue: History(layout.wrappedValue.arrangement, limit: historyDepth))
        title = paneTitle
        self.newPane = newPane
        self.content = content
    }

    public func allowsSplit(_ policy: @escaping @MainActor (Pane, Edge) -> Bool) -> Self {
        var workbench = self
        workbench.permitsSplit = policy
        return workbench
    }

    public func onNewTab(_ open: @escaping @MainActor (Pane) -> Void) -> Self {
        var workbench = self
        workbench.openTab = open
        return workbench
    }

    // --- [PRESENTATION]

    public var body: some View {
        let tabs = layout.orderedTabs
        let documents = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.document) })
        let visibleTabIDs = Set(layout.window.tree.visiblePanes.compactMap { pane in layout.groups[pane]?.selected?.id })
        let selected = layout.window.activePane.flatMap { layout.groups[$0]?.selected?.id }
        let declared = ForEach(tabs) { tab in
            content(tab).environment(\.commandScopeDepth, tab.id == selected ? commandScopeDepth.map { $0 + 2 } : nil).containerValue(\.workbenchTabID, tab.id.rawValue)
        }
        return Group(subviews: declared) { children in mounted(children, tabs: tabs, documents: documents) }.observeWindow(onChange: { window.attach(to: $0) }).onChange(of: documents, initial: true) {
            _, documents in mounts.retain(documents)
        }.onChange(of: visibleTabIDs, initial: true) { _, visible in mounts.show(visible) }.onChange(of: layout.arrangement, initial: true) { _, arrangement in
            history.current.holdsTheTabs(of: arrangement) ? history.commit(arrangement) : history.amend(arrangement)
        }
    }

    private func mounted(_ children: SubviewsCollection, tabs: [WorkbenchTab<Document>], documents: [WorkbenchTab<Document>.ID: Document]) -> some View {
        let entries = Dictionary(children.compactMap { child in child.containerValues.workbenchTabID.map { (WorkbenchTab<Document>.ID($0), child) } }, uniquingKeysWith: { first, _ in first })
        let panels = Dictionary(uniqueKeysWithValues: tabs.map { tab in (tab.id, entries[tab.id]?.containerValues.workbenchPane ?? WorkbenchPaneDescriptor(describing: tab.document)) })
        let state = Binding(get: { layout.window }, set: { layout = layout.replacingWindow($0) })
        return Workbench(state, panes: layout.orderedPanes + layout.groups.keys) { pane in groupView(pane, entries: entries, panels: panels) }.allowsSplit(permitsSplit).hosting(
            WorkbenchTabHosting(
                undo: history.canUndo ? { @MainActor in restore { $0.undo() } } : nil, redo: history.canRedo ? { @MainActor in restore { $0.redo() } } : nil,
                update: { [window] in window.adopt(documents, panels: panels) }))
    }

    private func groupView(_ pane: Pane, entries: [WorkbenchTab<Document>.ID: Subview], panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> some View {
        let group = layout.groups[pane] ?? WorkbenchTabGroup()
        let active = layout.window.activePane == pane
        return VStack(spacing: 0) {
            tabBar(of: pane, group: group, panels: panels, isActivePane: active)
            Group {
                switch group.selected.flatMap({ tab in entries[tab.id].map { (tab: tab, view: $0) } }) {
                case let selected?: WorkbenchTabSlot(id: selected.tab.id, document: selected.tab.document, content: selected.view, mounts: mounts, activates: active)
                case nil: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).modifier(
                WorkbenchZoneDrop<WorkbenchTab<Document>>(
                    isEnabled: drag.isUnderway, validate: { tab, edge in layout.owner(of: tab) != nil && edge.map { newPane != nil && permitsSplit(pane, $0) } ?? true },
                    perform: { tab, edge in
                        switch (edge, newPane) {
                        case (let placement?, let newPane?): move(tab, to: .split(newPane(), beside: pane, placement: placement))
                        case (.some, nil), (nil, _): move(tab, to: .group(pane))
                        }
                    }))
        }.workbenchPane(WorkbenchPaneDescriptor(title: title(pane))).commands(LocalizedStringResource.tabs, placement: .after(.saveItem)) {
            active ? commands(in: pane, group: group, panels: panels) : []
        }
    }

    private func tabBar(of pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor], isActivePane: Bool) -> some View {
        let padding = metrics.barPadding.length(or: theme.spacing.xs)
        let items = group.tabs
        let ids = items.map(\.id)
        let tabs = HStack(spacing: metrics.spacing.length(or: theme.spacing.xxs)) {
            ForEach(items) { tab in
                tabButton(tab, in: pane, group: group, panels: panels, isSelected: group.selected?.id == tab.id, isActivePane: isActivePane).onGeometryChange(for: CGFloat.self) { [pane] proxy in
                    proxy.frame(in: .named(pane)).midX
                } action: { center in
                    mounts.centers[tab.id] = center
                }.reorderItem(tab.id)
            }.reorderable()
            openTab.map { open in IconButton(LocalizedStringResource.newTab, systemImage: "plus") { open(pane) } }
        }
        let row = ZStack(alignment: .leading) {
            Color.clear.frame(height: 0).containerRelativeFrame(.horizontal) { width, _ in max(0, width - 2 * padding) }
            tabs
        }.background { Color.clear.contentShape(.rect).onTapGesture(count: 2) { openTab?(pane) } }.coordinateSpace(.named(pane))
        let reordered = row.reorders(items, along: .horizontal) { ids, destination in insert(ids, in: pane, at: destination) }.dragContainer(for: SplitDropPayload<WorkbenchTab<Document>>.self) {
            (ids: [WorkbenchTab<Document>.ID]) in ids.map(SplitDropPayload.init(id:))
        }.dragConfiguration(.movesWithinApp).onDragSessionUpdated { session in drag.follow(session) }.dropDestination(for: SplitDropPayload<WorkbenchTab<Document>>.self, isEnabled: drag.isUnderway) {
            payloads, session in
            let ids = payloads.map(\.id)
            switch destination(of: ids, over: session, in: group) {
            case let destination?: insert(ids, in: pane, at: destination)
            case nil: ()
            }
        }.dropConfiguration { session in
            destination(of: session.localSession?.draggedItemIDs(for: WorkbenchTab<Document>.ID.self) ?? [], over: session, in: group).map { DropConfiguration(operation: .move, destination: $0) }
                ?? DropConfiguration(operation: .forbidden)
        }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                reordered.padding(.horizontal, padding).onRovingMoveCommand(axes: .horizontal) { delta in
                    let current = focusedTabControl.flatMap { group[$0.id]?.id } ?? group.selected?.id
                    let next: WorkbenchTab<Document>.ID? =
                        switch delta {
                        case .left: RovingFocus.step(in: ids, current: current, offset: -1)
                        case .right: RovingFocus.step(in: ids, current: current, offset: 1)
                        case .home: ids.first
                        case .end: ids.last
                        default: nil
                        }
                    switch next {
                    case let target?:
                        focusedTabControl = .tab(target)
                        $layout.commit(layout.selecting(target, in: pane))
                        return true
                    case nil: return false
                    }
                }.onChange(of: ids) { previous, current in
                    switch focusedTabControl?.id {
                    case let id? where previous.contains(id) && !current.contains(id):
                        focusedTabControl = RovingFocus.reconcile(in: current, current: id, previousOrder: previous).map(TabControlFocus.tab)
                    default: ()
                    }
                }
            }.scrollIndicators(.hidden).onChange(of: group.selected?.id, initial: true) { _, selected in
                switch selected {
                case let id?: proxy.scrollTo(id)
                case nil: ()
                }
            }
        }.surface(.material(.bar), in: Rectangle())
    }

    private func tabButton(
        _ tab: WorkbenchTab<Document>, in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor], isSelected: Bool, isActivePane: Bool
    ) -> some View {
        let panel = panels[tab.id] ?? WorkbenchPaneDescriptor(describing: tab.document)
        let closeTitle = panel.closeTitle
        let pinned = tab.isPinned(in: panels)
        let isFocused = focusedTabControl == .tab(tab.id)
        let isCloseFocused = focusedTabControl == .close(tab.id)
        let isTabActive = isSelected && isActivePane && appearsActive
        let tabShape = metrics.cornerRadius.flatMap(\.nonnegativeFinite).map { radius in ConcentricRectangle(corners: .fixed(radius), isUniform: true) } ?? theme.surfaceShape(.control)
        let inset = metrics.horizontalPadding.length(or: theme.spacing.sm)
        let closeSpace = metrics.contentSpacing.length(or: theme.spacing.sm) + theme.spacing.xl
        let closes: @MainActor () -> Void = { window.requestClose(tab.id, closing) }
        let (trailing, onClose): (CGFloat, (@MainActor () -> Void)?) = pinned ? (inset, nil) : (closeSpace, closes)
        let selection = theme.colors.selected.swiftUIColor.opacity(isActivePane && appearsActive ? 1 : theme.controls.inactiveOpacity)
        let (traits, fill): (AccessibilityTraits, SwiftUI::Color) = isSelected ? (.isSelected, selection) : ([], .clear)
        let label = HStack(spacing: metrics.labelSpacing.length(or: theme.spacing.xs)) {
            WorkbenchPaneLabel(panel: panel, spacing: metrics.labelSpacing, isPreview: tab.kind == .preview)
            pinned ? Image(systemName: "pin.fill").accessibilityLabel(Text(.pinned)) : nil
        }.padding(.leading, inset).padding(.trailing, trailing).padding(.vertical, metrics.verticalPadding.length(or: theme.spacing.xs)).contentShape(tabShape)
        let button = Button {
            select(tab.id, in: pane)
        } label: {
            label
        }.buttonStyle(.plain).focused($focusedTabControl, equals: .tab(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: tabShape).simultaneousGesture(
            TapGesture(count: 2).onEnded { layout = layout.settingKind(.regular, of: tab.id, in: pane) }, isEnabled: tab.kind == .preview
        ).accessibilityAddTraits(traits).accessibilityActions { onClose.map { Button(closeTitle, action: $0) } }
        let closeButton = onClose.map { action in
            Button(action: action) { Image(systemName: "xmark").accessibilityLabel(Text(closeTitle)).frame(width: theme.spacing.xl).frame(maxHeight: .infinity).contentShape(.rect) }.buttonStyle(
                .plain
            ).focused($focusedTabControl, equals: .close(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isCloseFocused, tier: .pill).disabled(window.closing.contains(tab.id))
        }
        return button.modifier(TabCloseOverlay(isEngaged: isSelected || isFocused || isCloseFocused, close: closeButton)).font(theme.typography.caption).foregroundStyle(
            isTabActive ? theme.colors.primary : theme.colors.secondary
        ).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity).background(fill, in: tabShape).contextMenu { tabMenu(tab, in: pane, group: group, panels: panels, onClose: onClose) }
    }

    @ContentBuilder private func tabMenu(
        _ tab: WorkbenchTab<Document>, in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor], onClose: (@MainActor () -> Void)?
    ) -> some View {
        let others = group.closable(besides: tab.id, panels: panels).map(\.id)
        let following = group.closable(besides: tab.id, toward: layoutDirection == .rightToLeft ? .back : .forward, panels: panels).map(\.id)
        let panes = layout.window.tree.leaves.filter { $0 != pane }
        let placements = newPane == nil ? [] : Edge.sides.filter { permitsSplit(pane, $0) }
        onClose.map { Button(LocalizedStringResource.closeTab, action: $0) }
        others.isEmpty ? nil : Button(LocalizedStringResource.closeOtherTabs) { window.requestClose(others, closing) }
        following.isEmpty ? nil : Button(LocalizedStringResource.closeTabsToTheRight) { window.requestClose(following, closing) }
        Divider()
        Button(tab.kind == .pinned ? LocalizedStringResource.unpinTab : LocalizedStringResource.pinTab) { layout = layout.settingKind(tab.kind == .pinned ? .regular : .pinned, of: tab.id, in: pane) }
        tab.kind == .preview ? Button(LocalizedStringResource.keepTab) { layout = layout.settingKind(.regular, of: tab.id, in: pane) } : nil
        panes.isEmpty && placements.isEmpty
            ? nil
            : Menu(LocalizedStringResource.moveTab) {
                ForEach(panes, id: \.self) { target in Button(title(target)) { move(tab.id, to: .group(target)) } }
                newPane.map { newPane in ForEach(placements, id: \.self) { placement in Button(placement.titles.split) { move(tab.id, to: .split(newPane(), beside: pane, placement: placement)) } } }
            }
    }

    private func destination(
        of ids: [WorkbenchTab<Document>.ID], over session: DropSession, in group: WorkbenchTabGroup<Document>
    ) -> ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination? {
        switch (ids.first, session.reorderDestination(for: WorkbenchTab<Document>.self)) {
        case (nil, _): return nil
        case (.some, _) where ids.contains(where: { layout.owner(of: $0) == nil }): return nil
        case (.some, let destination?): return destination
        case (.some, nil) where ids.allSatisfy({ group[$0] == nil }):
            let next = group.tabs.first(centeredPast: session.location.x, in: layoutDirection) { tab in mounts.centers[tab.id] }?.id
            return .init(position: next.map { .before($0) } ?? .end)
        case (.some, nil): return nil
        }
    }

    private func insert(_ ids: [WorkbenchTab<Document>.ID], in pane: Pane, at destination: ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination) {
        let anchor: WorkbenchTab<Document>.ID? =
            switch destination.position {
            case .before(let id): id
            case .end: nil
            }
        let next = layout.moving(ids, into: pane, before: anchor, allowsSplit: permitsSplit)
        ids.filter { id in next.owner(of: id)?.pane != layout.owner(of: id)?.pane }.forEach { id in mounts.centers.removeValue(forKey: id) }
        show(next, focusing: ids.contains { focusedTabControl == .tab($0) } ? nil : ids.last)
    }

    private func commands(in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> [Command] {
        let (ids, selected) = (group.tabs.map(\.id), group.selected)
        let position = selected.flatMap { tab in ids.firstIndex(of: tab.id) }
        let target = Target(pane: pane, occurrence: selected.flatMap { tab in window.occurrence(of: tab.id) })
        let moving: [Command] = [
            Command("interface.workbench.tabs.move-backward", LocalizedStringResource.moveTabBackward, isEnabled: position.map { $0 > 0 } ?? false) { shift(by: -1, in: pane) },
            Command("interface.workbench.tabs.move-forward", LocalizedStringResource.moveTabForward, isEnabled: position.map { $0 < ids.count - 1 } ?? false) { shift(by: 1, in: pane) }
        ]
        let stepping: [Command] = [
            Command("interface.workbench.tabs.back", LocalizedStringResource.goBackInTabs, isEnabled: group.stepping(.back) != nil) { step(.back, in: pane) },
            Command("interface.workbench.tabs.forward", LocalizedStringResource.goForwardInTabs, isEnabled: group.stepping(.forward) != nil) { step(.forward, in: pane) }
        ]
        let selecting = selectionCommands(in: pane, isEnabled: ids.count > 1)
        let selection: [Command] = closingCommands(for: selected, in: group, panels: panels) + moving + stepping + selecting
        return selection.map { command in command.targeting(target) } + openingCommands(in: pane)
    }

    private func closingCommands(for selected: WorkbenchTab<Document>?, in group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> [Command] {
        let others = selected.map { tab in group.closable(besides: tab.id, panels: panels).map(\.id) } ?? []
        let isClosable = selected.map { tab in !tab.isPinned(in: panels) && !window.closing.contains(tab.id) } ?? false
        let close: @MainActor @Sendable () async -> Void = {
            switch selected {
            case let tab?: await window.close(tab.id, closing)
            case nil: ()
            }
        }
        let closeTab = Command("interface.workbench.tabs.close", LocalizedStringResource.closeTab, systemImage: "xmark", shortcuts: [.key("w")], isEnabled: isClosable, action: close)
        let closeOthers = Command(
            "interface.workbench.tabs.close-others", LocalizedStringResource.closeOtherTabs, shortcuts: [.key("w", modifiers: [.command, .option])], alternate: .init(of: closeTab.id),
            isEnabled: !others.isEmpty
        ) { await window.close(others, closing) }
        return [closeTab, closeOthers]
    }

    private func selectionCommands(in pane: Pane, isEnabled: Bool) -> [Command] {
        let reversed = PhysicalShortcut(SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.control, .shift]))
        let stated: [CommandShortcut?] = [.key(.tab, modifiers: [.control, .shift]), reversed.map(CommandShortcut.physical)]
        let backward = stated.compactMap(\.self)
        return [
            Command("interface.workbench.tabs.previous", LocalizedStringResource.previousTab, shortcuts: backward, isEnabled: isEnabled) { selectNeighbor(backward: true, in: pane) },
            Command("interface.workbench.tabs.next", LocalizedStringResource.nextTab, shortcuts: [.key(.tab, modifiers: .control)], isEnabled: isEnabled) { selectNeighbor(backward: false, in: pane) }
        ]
    }

    private func openingCommands(in pane: Pane) -> [Command] {
        let reopen = Command("interface.workbench.tabs.reopen", LocalizedStringResource.reopenClosedTab, shortcuts: [.key("t", modifiers: [.command, .shift])], isEnabled: !layout.closed.isEmpty) {
            show(layout.reopening(allowsSplit: permitsSplit))
        }
        let open = openTab.map { open in Command("interface.workbench.tabs.new", LocalizedStringResource.newTab, systemImage: "plus", shortcuts: [.key("t")]) { open(pane) } }
        return [reopen.targeting(layout.closed.last?.tab.id)] + (open.map { command in [command.targeting(pane)] } ?? [])
    }

    // --- [LAYOUT]

    private func select(_ id: WorkbenchTab<Document>.ID?, in pane: Pane) {
        switch id.flatMap({ layout.groups[pane]?[$0] }) {
        case let tab?:
            let next = layout.selecting(tab.id, in: pane, allowsSplit: permitsSplit)
            mounts.requestFocus(tab.id, alreadySelected: next == layout)
            $layout.commit(next)
        case nil: ()
        }
    }

    private func selectNeighbor(backward: Bool, in pane: Pane) {
        let group = layout.groups[pane]
        select(FocusTrap.nextTarget(in: group?.tabs.map(\.id) ?? [], current: group?.selected?.id, backward: backward), in: pane)
    }

    private func shift(by offset: Int, in pane: Pane) {
        let tabs = layout.groups[pane]?.tabs.map(\.id) ?? []
        let selected = layout.groups[pane]?.selected?.id
        let remaining = tabs.filter { $0 != selected }
        switch (selected, tabs.firstIndex { $0 == selected }.map { $0 + offset }) {
        case (let id?, let place?) where 0...remaining.count ~= place: move(id, to: .group(pane, before: remaining.dropFirst(place).first))
        case (_, _): ()
        }
    }

    private func step(_ direction: NavigationDirection, in pane: Pane) { show(layout.stepping(direction, in: pane, allowsSplit: permitsSplit)) }

    private func move(_ id: WorkbenchTab<Document>.ID, to target: WorkbenchTabLayout<Pane, Document>.Destination) { show(layout.moving(id, to: target, allowsSplit: permitsSplit), focusing: id) }

    private func restore(_ step: (inout History<WorkbenchTabLayout<Pane, Document>.Arrangement>) -> Bool) { show(step(&history) ? layout.restoring(history.current) : nil) }

    private func show(_ next: WorkbenchTabLayout<Pane, Document>?) { show(next, focusing: next.flatMap { layout in layout.window.activePane.flatMap { layout.groups[$0]?.selected?.id } }) }

    private func show(_ next: WorkbenchTabLayout<Pane, Document>?, focusing tab: WorkbenchTab<Document>.ID?) {
        switch next {
        case let next? where next != layout:
            mounts.requestFocus(tab)
            layout = next
        case .some, nil: ()
        }
    }

    // --- [CLOSING]

    private var closing: WorkbenchWindow<WorkbenchTab<Document>.ID, Document>.Closing { .init(overlays: overlays) { id in finishClosing(id) } }

    private func finishClosing(_ id: WorkbenchTab<Document>.ID) {
        switch layout.owner(of: id)?.pane {
        case let owner?:
            let next = layout.closing(id, in: owner)
            let wasActive = layout.window.activePane == owner && layout.groups[owner]?.selected?.id == id
            mounts.requestFocus(wasActive ? next.groups[owner]?.selected?.id : nil)
            layout = next
        case nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchTabID: UUID? }
