internal import AppKit
internal import Color
public import Foundation
internal import Keyboard
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private struct TabStrip<ID: Hashable & Sendable, Content: View>: View {
    let selection: ID?
    let tabs: (Binding<[ID: CGFloat]>) -> Content

    @State private var centers: [ID: CGFloat] = [:]
    @State private var position = ScrollPosition(idType: ID.self)

    var body: some View {
        ScrollView(.horizontal) { tabs($centers) }.scrollIndicators(.hidden).scrollPosition($position).onChange(of: selection, initial: true) { _, selected in
            selected.map { position.scrollTo(id: $0) }
        }
    }
}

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
    private let closedTabLimit: Int?
    private let content: @MainActor (WorkbenchTab<Document>) -> Content
    private var permitsSplit: @MainActor (Pane, Edge) -> Bool = { _, _ in true }
    private var openTab: (@MainActor (Pane) -> Void)?

    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics.tab) private var metrics
    @Environment(\.workbenchRetainedTabs) private var retention

    @State private var window = WorkbenchWindow<WorkbenchTab<Document>.ID, Document>()
    @State private var mounts = WorkbenchTabMounts<WorkbenchTab<Document>.ID, Document>()
    @State private var drag = SplitDrag()
    @State private var history: History<WorkbenchTabLayout<Pane, Document>.Arrangement>

    @FocusState private var focusedTabControl: TabControlFocus?

    public init(
        _ layout: Binding<WorkbenchTabLayout<Pane, Document>>, paneTitle: @escaping (Pane) -> LocalizedStringResource, newPane: (@MainActor () -> Pane)? = nil, historyDepth: Int = 64,
        rememberingClosedTabs: Int? = nil, @ContentBuilder content: @escaping @MainActor (WorkbenchTab<Document>) -> Content
    ) {
        _layout = layout
        _history = State(initialValue: History(layout.wrappedValue.arrangement, limit: historyDepth))
        title = paneTitle
        self.newPane = newPane
        closedTabLimit = rememberingClosedTabs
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
        let selected = layout.window.activePane.flatMap { layout.groups[$0]?.selected?.id }
        let declared = ForEach(tabs) { tab in
            content(tab).environment(\.commandScopeDepth, tab.id == selected ? commandScopeDepth.map { $0 + 2 } : nil).containerValue(\.workbenchTabID, tab.id.rawValue)
        }
        return Group(subviews: declared) { children in mounted(children, tabs: tabs, documents: documents) }.observeWindow(onChange: { window.attach(to: $0) }).onChange(
            of: layout.arrangement, initial: true
        ) { _, arrangement in history.current.holdsTheTabs(of: arrangement) ? history.commit(arrangement) : history.amend(arrangement) }
    }

    private func mounted(_ children: SubviewsCollection, tabs: [WorkbenchTab<Document>], documents: [WorkbenchTab<Document>.ID: Document]) -> some View {
        let entries = Dictionary(children.compactMap { child in child.containerValues.workbenchTabID.map { (WorkbenchTab<Document>.ID($0), child) } }, uniquingKeysWith: { first, _ in first })
        let panels = Dictionary(
            uniqueKeysWithValues: tabs.map { tab in
                var panel = entries[tab.id]?.containerValues.workbenchPane ?? WorkbenchPaneDescriptor(describing: tab.document)
                panel.isPinned = panel.isPinned || tab.kind == .pinned
                return (tab.id, panel)
            })
        let state = Binding(get: { layout.window }, set: { layout = layout.replacingWindow($0) })
        let visible = Set(layout.window.tree.visiblePanes.compactMap { pane in layout.groups[pane]?.selected?.id })
        return Workbench(state, panes: layout.orderedPanes + layout.groups.keys) { pane in groupView(pane, entries: entries, panels: panels) }.allowsSplit(permitsSplit).hosting(
            WorkbenchTabHosting(
                undo: history.canUndo ? { @MainActor in restore { $0.undo() } } : nil, redo: history.canRedo ? { @MainActor in restore { $0.redo() } } : nil,
                update: { [window, mounts, retention] in
                    mounts.retain(documents, visible: visible, detachedLimit: retention)
                    window.adopt(documents, panels: panels)
                }))
    }

    private func groupView(_ pane: Pane, entries: [WorkbenchTab<Document>.ID: Subview], panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> some View {
        let group = layout.groups[pane] ?? WorkbenchTabGroup()
        let active = layout.window.activePane == pane
        return VStack(spacing: 0) {
            TabStrip(selection: group.selected?.id) { centers in tabBar(of: pane, group: group, centers: centers, panels: panels, isActivePane: active) }.surface(
                .material(metrics.material), in: Rectangle())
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
        }.workbenchPane(WorkbenchPaneDescriptor(title: title(pane), size: group.selected.flatMap { panels[$0.id]?.size })).commands(LocalizedStringResource.tabs, placement: .after(.saveItem)) {
            active ? commands(in: pane, group: group, panels: panels) : []
        }
    }

    private func tabBar(
        of pane: Pane, group: WorkbenchTabGroup<Document>, centers: Binding<[WorkbenchTab<Document>.ID: CGFloat]>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor], isActivePane: Bool
    ) -> some View {
        let padding = metrics.barPadding?.nonnegativeFinite ?? theme.spacing.xs
        let items = group.tabs
        let ids = group.ids
        let tabs = HStack(spacing: metrics.spacing?.nonnegativeFinite ?? theme.spacing.xxs) {
            ForEach(items) { tab in
                tabButton(tab, in: pane, group: group, panels: panels, isSelected: group.selected?.id == tab.id, isActivePane: isActivePane).onGeometryChange(for: CGFloat.self) { [pane] proxy in
                    proxy.frame(in: .named(pane)).midX
                } action: { center in
                    centers.wrappedValue[tab.id] = center
                }.onDisappear { centers.wrappedValue[tab.id] = nil }.reorderItem(tab.id)
            }.reorderable()
            openTab.map { open in IconButton(LocalizedStringResource.newTab, systemImage: "plus") { open(pane) } }
        }
        let row = ZStack(alignment: .leading) {
            Color.clear.frame(height: 0).containerRelativeFrame(.horizontal) { width, _ in max(0, width - 2 * padding) }
            tabs.scrollTargetLayout()
        }.background { Color.clear.contentShape(.rect).onTapGesture(count: 2) { openTab?(pane) } }.coordinateSpace(.named(pane))
        let reordered = row.reorders(items, along: .horizontal) { ids, destination in insert(ids, in: pane, at: destination) }.dragContainer(for: SplitDropPayload<WorkbenchTab<Document>>.self) {
            (ids: [WorkbenchTab<Document>.ID]) in ids.map(SplitDropPayload.init(id:))
        }.dragConfiguration(.movesWithinApp).onDragSessionUpdated { session in drag.follow(session) }.dropDestination(for: SplitDropPayload<WorkbenchTab<Document>>.self, isEnabled: drag.isUnderway) {
            payloads, session in
            let ids = payloads.map(\.id)
            let local = session.localSession?.draggedItemIDs(for: WorkbenchTab<Document>.ID.self)
            switch ids == local ? destination(of: ids, over: session, in: group, centers: centers.wrappedValue) : nil {
            case let destination?: insert(ids, in: pane, at: destination)
            case nil: ()
            }
        }.dropConfiguration { session in
            destination(of: session.localSession?.draggedItemIDs(for: WorkbenchTab<Document>.ID.self) ?? [], over: session, in: group, centers: centers.wrappedValue).map { destination in
                DropConfiguration(operation: .move, destination: destination)
            } ?? DropConfiguration(operation: .forbidden)
        }
        return reordered.padding(.horizontal, padding).onRovingMoveCommand(axes: .horizontal) { delta in
            let current = focusedTabControl.flatMap { group[$0.id]?.id } ?? group.selected?.id
            switch RovingFocus.step(in: ids, current: current, delta: delta, along: .horizontal) {
            case let target?:
                $layout.commit(layout.selecting(target, in: pane, allowsSplit: permitsSplit))
                let accepted = layout.window.activePane == pane && layout.groups[pane]?.selected?.id == target
                focusedTabControl = accepted ? .tab(target) : focusedTabControl
                return accepted
            case nil: return false
            }
        }.onChange(of: ids) { previous, current in
            switch focusedTabControl?.id {
            case let id? where previous.contains(id) && !current.contains(id): focusedTabControl = RovingFocus.reconcile(in: current, current: id, previousOrder: previous).map(TabControlFocus.tab)
            default: ()
            }
        }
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
        let inset = metrics.horizontalPadding?.nonnegativeFinite ?? theme.spacing.sm
        let closeWidth = metrics.closeWidth?.positiveFinite ?? theme.spacing.xl
        let closeSpace = (metrics.contentSpacing?.nonnegativeFinite ?? theme.spacing.sm) + closeWidth
        let closes: @MainActor () -> Void = { window.requestClose(tab.id, closing) }
        let (trailing, onClose): (CGFloat, (@MainActor () -> Void)?) = pinned ? (inset, nil) : (closeSpace, closes)
        let selection = theme.colors.selected.swiftUIColor.opacity(isActivePane && appearsActive ? 1 : theme.controls.inactiveOpacity)
        let (traits, fill): (AccessibilityTraits, SwiftUI::Color) = isSelected ? (.isSelected, selection) : ([], .clear)
        let label = HStack(spacing: metrics.labelSpacing?.nonnegativeFinite ?? theme.spacing.xs) {
            WorkbenchPaneLabel(panel: panel, spacing: metrics.labelSpacing, isPreview: tab.kind == .preview)
            pinned ? Image(systemName: "pin.fill").accessibilityLabel(Text(.pinned)) : nil
        }.padding(.leading, inset).padding(.trailing, trailing).padding(.vertical, metrics.verticalPadding?.nonnegativeFinite ?? theme.spacing.xs).contentShape(tabShape)
        let button = Button {
            select(tab.id, in: pane)
        } label: {
            label
        }.buttonStyle(.plain).focused($focusedTabControl, equals: .tab(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: tabShape).simultaneousGesture(
            TapGesture(count: 2).onEnded { layout = layout.settingKind(.regular, of: tab.id, in: pane) }, isEnabled: tab.kind == .preview
        ).accessibilityAddTraits(traits).accessibilityActions { onClose.map { Button(closeTitle, action: $0) } }
        let closeButton = onClose.map { action in
            Button(action: action) { Image(systemName: "xmark").accessibilityLabel(Text(closeTitle)).frame(width: closeWidth).frame(maxHeight: .infinity).contentShape(.rect) }.buttonStyle(.plain)
                .focused($focusedTabControl, equals: .close(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isCloseFocused, tier: .pill).disabled(window.isClosing(tab.id))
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
        of ids: [WorkbenchTab<Document>.ID], over session: DropSession, in group: WorkbenchTabGroup<Document>, centers: [WorkbenchTab<Document>.ID: CGFloat]
    ) -> ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination? {
        switch (ids.first, session.reorderDestination(for: WorkbenchTab<Document>.self)) {
        case (nil, _): return nil
        case (.some, _) where ids.count != Set(ids).count || ids.contains(where: { layout.owner(of: $0) == nil }): return nil
        case (.some, let destination?):
            return switch destination.position {
            case .before(let anchor): group[anchor] == nil ? nil : destination
            case .end: destination
            }
        case (.some, nil) where ids.allSatisfy({ group[$0] == nil }):
            let next = group.ids.first(centeredPast: session.location.x, in: layoutDirection) { centers[$0] }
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
        show(next, focusing: ids.contains { focusedTabControl == .tab($0) } ? nil : ids.last)
    }

    private func commands(in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> [Command] {
        let (ids, selected) = (group.ids, group.selected)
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
        let isClosable = selected.map { tab in !tab.isPinned(in: panels) && !window.isClosing(tab.id) } ?? false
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
        ) { await window.close(others.compactMap(window.occurrence), closing) }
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
        return [reopen.targeting(layout.closed.last?.occurrence)] + (open.map { command in [command.targeting(pane)] } ?? [])
    }

    // --- [LAYOUT]

    private var closing: WorkbenchWindow<WorkbenchTab<Document>.ID, Document>.Closing { .init(overlays: overlays, remainsOpen: { layout.owner(of: $0) != nil }, commit: finishClosing) }

    private func select(_ id: WorkbenchTab<Document>.ID?, in pane: Pane) {
        switch id.flatMap({ layout.groups[pane]?[$0] }) {
        case let tab?:
            let next = layout.selecting(tab.id, in: pane, allowsSplit: permitsSplit)
            let selected = next == layout
            $layout.commit(next)
            mounts.requestFocus(layout == next && next.window.activePane == pane ? tab.id : nil, alreadySelected: selected)
        case nil: ()
        }
    }

    private func selectNeighbor(backward: Bool, in pane: Pane) {
        let group = layout.groups[pane]
        select(FocusTrap.nextTarget(in: group?.ids ?? [], current: group?.selected?.id, backward: backward), in: pane)
    }

    private func shift(by offset: Int, in pane: Pane) {
        let tabs = layout.groups[pane]?.ids ?? []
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
            layout = next
            mounts.requestFocus(layout == next ? tab : nil)
        case .some, nil: ()
        }
    }

    private func finishClosing(_ id: WorkbenchTab<Document>.ID) {
        switch layout.owner(of: id)?.pane {
        case let owner?:
            let next = layout.closing(id, in: owner, remembering: closedTabLimit)
            let wasActive = layout.window.activePane == owner && layout.groups[owner]?.selected?.id == id
            $layout.commit(next)
            mounts.requestFocus(wasActive && layout.owner(of: id) == nil ? layout.groups[owner]?.selected?.id : nil)
        case nil: ()
        }
    }
}

@MainActor private final class WorkbenchTabMount {
    let view: NSHostingView<HostedContent<Subview>>
    fileprivate weak var responder: NSView?
    fileprivate weak var slot: WorkbenchTabSlotView?

    init(_ content: HostedContent<Subview>) {
        view = NSHostingView(rootView: content)
        view.sizingOptions = []
        view.autoresizingMask = [.width, .height]
    }

    fileprivate func bridge(_ options: NSHostingSceneBridgingOptions) {
        switch options {
        case view.sceneBridgingOptions: ()
        default: view.sceneBridgingOptions = options
        }
    }
}

@MainActor private final class WorkbenchTabMounts<ID: Hashable & Sendable, Document: Hashable> {
    private struct Entry {
        let document: Document
        let mount: WorkbenchTabMount
    }

    private(set) var preferredFocus: ID?
    private var hosts: OrderedDictionary<ID, Entry> = [:]
    private var visible: Set<ID> = []
    private var detachedLimit = 0

    // --- [HOSTS]

    fileprivate func host(_ slot: WorkbenchTabSlot<ID, Document>, environment: EnvironmentValues, transaction: Transaction) -> WorkbenchTabMount {
        switch hosts[slot.id] {
        case let entry? where entry.document == slot.document:
            hosts.removeValue(forKey: slot.id)
            hosts[slot.id] = entry
            entry.mount.view.update(slot.content, environment: environment, transaction: transaction)
            return entry.mount
        case let replaced:
            replaced?.mount.slot?.detach()
            hosts.removeValue(forKey: slot.id)
            let mount = WorkbenchTabMount(HostedContent(slot.content, environment: environment))
            hosts[slot.id] = Entry(document: slot.document, mount: mount)
            prune(keeping: slot.id)
            return mount
        }
    }

    fileprivate func bridge(_ options: NSHostingSceneBridgingOptions, to active: WorkbenchTabMount) { hosts.values.forEach { entry in entry.mount.bridge(entry.mount === active ? options : []) } }

    fileprivate func prune(keeping pinned: ID? = nil) {
        let detached = hosts.elements.filter { id, entry in entry.mount.slot == nil && !visible.contains(id) && id != pinned }.map(\.key)
        detached.dropLast(detachedLimit).forEach { id in hosts.removeValue(forKey: id) }
    }

    func retain(_ documents: [ID: Document], visible ids: Set<ID>, detachedLimit limit: Int) {
        visible = ids
        detachedLimit = max(0, limit)
        let retired = hosts.elements.filter { id, entry in documents[id] != entry.document }
        retired.forEach { id, entry in
            resolveFocus(id)
            entry.mount.slot?.detach(pruning: false)
            hosts.removeValue(forKey: id)
        }
        preferredFocus = preferredFocus.flatMap { ids.contains($0) ? $0 : nil }
        prune()
    }

    // --- [FOCUS]

    func requestFocus(_ id: ID?, alreadySelected: Bool = false) {
        preferredFocus = id ?? preferredFocus
        switch id.flatMap({ id in hosts[id]?.mount.slot.map { (id: id, slot: $0) } }) {
        case let shown? where alreadySelected: shown.slot.requestFocus { [weak self, id = shown.id] in self?.resolveFocus(id) }
        case .some, nil: ()
        }
    }

    func resolveFocus(_ id: ID) { preferredFocus = preferredFocus == id ? nil : preferredFocus }
}

final class WorkbenchTabSlotView: NSView {
    fileprivate var onDetach: (@MainActor () -> Void)?
    private var host: WorkbenchTabMount?
    private var inheritsFocus = false
    private var focusTask: Task<Void, any Error>?
    private var onFocus: (@MainActor () -> Void)?

    isolated deinit { focusTask?.cancel() }

    fileprivate func mount(_ next: WorkbenchTabMount, onFocus: (@MainActor () -> Void)?) {
        switch host {
        case let held? where held === next: ()
        case .some, nil: replaceHost(with: next)
        }
        requestFocus(onFocus)
    }

    fileprivate func requestFocus(_ onFocus: (@MainActor () -> Void)?) {
        self.onFocus = onFocus
        scheduleFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleFocus()
    }

    override func layout() {
        super.layout()
        scheduleFocus()
    }

    func scheduleFocus() { focusTask = focusTask ?? (inheritsFocus || onFocus != nil ? resolving() : nil) }

    func focusContent(in window: NSWindow) -> Bool {
        host.map { mount in
            FocusTrap.containsResponder(window.firstResponder, inside: mount.view) || FocusTrap.restoreResponder(mount.responder, inside: mount.view, in: window)
                || FocusTrap.focusInitialTarget(inside: mount.view, in: window)
        } ?? false
    }

    fileprivate func detach(pruning: Bool = true) {
        let detached = host.take()
        focusTask.take()?.cancel()
        (inheritsFocus, onFocus) = (false, nil)
        switch (detached, FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder)) {
        case (let mount?, let view?) where view === mount.view || view.isDescendant(of: mount.view): mount.responder = view
        case (_, _): ()
        }
        detached?.slot = nil
        detached?.bridge([])
        detached?.view.removeFromSuperview()
        (pruning ? onDetach : nil)?()
    }

    private func replaceHost(with next: WorkbenchTabMount) {
        let hadFocus = FocusTrap.containsResponder((unsafe window)?.firstResponder, inside: self)
        detach(pruning: false)
        next.slot?.detach(pruning: false)
        inheritsFocus = hadFocus
        next.view.frame = bounds
        addSubview(next.view)
        host = next
        next.slot = self
        onDetach?()
    }

    private func resolving() -> Task<Void, any Error> {
        Task { @MainActor [weak self] in
            try Task.checkCancellation()
            self?.resolveFocus()
        }
    }

    private func resolveFocus() {
        focusTask = nil
        switch unsafe window {
        case let window? where window.isKeyWindow && window.attachedSheet == nil && !isHiddenOrHasHiddenAncestor && !bounds.isEmpty && focusContent(in: window):
            inheritsFocus = false
            onFocus.take()?()
        case .some, nil: ()
        }
    }
}

private struct WorkbenchTabSlot<ID: Hashable & Sendable, Document: Hashable>: NSViewRepresentable {
    let id: ID
    let document: Document
    let content: Subview
    let mounts: WorkbenchTabMounts<ID, Document>
    let activates: Bool

    func makeNSView(context _: Context) -> WorkbenchTabSlotView { WorkbenchTabSlotView() }

    func updateNSView(_ view: WorkbenchTabSlotView, context: Context) {
        let options = context.environment.workbenchSceneBridging
        var environment = context.environment
        environment.workbenchSceneBridging = []
        view.onDetach = { [weak mounts] in mounts?.prune() }
        let host = mounts.host(self, environment: environment, transaction: context.transaction)
        let onFocus: @MainActor () -> Void = { [weak mounts, id] in mounts?.resolveFocus(id) }
        view.mount(host, onFocus: activates && mounts.preferredFocus == id ? onFocus : nil)
        activates ? mounts.bridge(options, to: host) : host.bridge([])
    }

    static func dismantleNSView(_ view: WorkbenchTabSlotView, coordinator _: Void) { view.detach() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchTabID: UUID? }

extension EnvironmentValues { @Entry fileprivate var workbenchRetainedTabs = 6 }

extension View { public func workbenchRetainedTabs(_ count: Int) -> some View { environment(\.workbenchRetainedTabs, count) } }
