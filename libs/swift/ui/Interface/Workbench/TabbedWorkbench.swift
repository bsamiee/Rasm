internal import AppKit
private import CasePathsCore
internal import Color
public import Foundation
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
            position = selected.map { ScrollPosition(id: $0) } ?? position
        }
    }
}

private struct TabCloseOverlay<Close: View>: ViewModifier {
    let isEngaged: Bool
    let close: Close?

    @Environment(\.workbenchMetrics.tab.closeVisibility) private var visibility

    func body(content: Content) -> some View { content.overlay(alignment: .trailing) { close.shownOnHover() }.hoverScope(isEngaged: visibility == .always || isEngaged) }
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
    @Environment(\.workbenchConfiguration) private var configuration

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
        let selected = layout.activeTab?.id
        let declared = ForEach(tabs) { tab in
            content(tab).environment(\.commandScopeDepth, tab.id == selected ? WorkbenchScope.tab.depth(under: commandScopeDepth) : nil).containerValue(\.workbenchTabID, tab.id.rawValue)
        }
        return Group(subviews: declared) { children in mounted(children, tabs: tabs, documents: documents) }.observeWindow(onChange: { window.attach(to: $0) }).onChange(
            of: layout.arrangement, initial: true
        ) { _, arrangement in
            let record: (inout History<WorkbenchTabLayout<Pane, Document>.Arrangement>) -> Void = history.current.holdsTheTabs(of: arrangement) ? { $0.commit(arrangement) } : { $0.amend(arrangement) }
            record(&history)
        }
    }

    private func mounted(_ children: SubviewsCollection, tabs: [WorkbenchTab<Document>], documents: [WorkbenchTab<Document>.ID: Document]) -> some View {
        let entries = Dictionary(children.compactMap { child in child.containerValues.workbenchTabID.map { (WorkbenchTab<Document>.ID($0), child) } }, uniquingKeysWith: { first, _ in first })
        let panels = Dictionary(
            uniqueKeysWithValues: tabs.map { tab in
                var panel = entries[tab.id]?.containerValues.workbenchPane ?? .untitled
                panel.isPinned = panel.isPinned || tab.kind == .pinned
                return (tab.id, panel)
            })
        let state = Binding(get: { layout.window }, set: { layout = layout.replacingWindow($0) })
        let visible = Set(layout.window.tree.visiblePanes.compactMap { pane in layout.groups[pane]?.selected?.id })
        return Workbench(state, panes: layout.orderedPanes + layout.groups.keys) { pane in groupView(pane, entries: entries, panels: panels) }.allowsSplit(permitsSplit).hosting(
            WorkbenchTabHosting(
                undo: history.canUndo ? { @MainActor in restore { $0.undo() } } : nil, redo: history.canRedo ? { @MainActor in restore { $0.redo() } } : nil,
                update: { [window, mounts, retention = configuration.retainedTabs] in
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
                        case (let placement?, let newPane?): move(tab, to: .split(newPane(), beside: pane, placement: placement, ratio: configuration.splitRatio))
                        case (.some, nil), (nil, _): move(tab, to: .group(pane))
                        }
                    }))
        }.workbenchPane(WorkbenchPaneDescriptor(title: title(pane), size: group.selected.flatMap { panels[$0.id]?.size })).commands(LocalizedStringResource.tabs, placement: configuration.tabCommands)
        { active ? commands(in: pane, group: group, panels: panels) : [] }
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
            openTab.map { open in IconButton(Text(.newTab), icon: .artwork(.symbol(theme.symbols.add))) { open(pane) } }
        }
        let row = ZStack(alignment: .leading) {
            Color.clear.frame(height: 0).containerRelativeFrame(.horizontal) { width, _ in max(0, width - 2 * padding) }
            tabs.scrollTargetLayout()
        }.background { Color.clear.contentShape(.rect).onTapGesture(count: 2) { openTab?(pane) } }.coordinateSpace(.named(pane))
        let reordered = row.reorders(items, id: \.id, along: .horizontal) { ids, destination in insert(ids, in: pane, at: destination) }.dragContainer(
            for: SplitDropPayload<WorkbenchTab<Document>>.self
        ) { (ids: [WorkbenchTab<Document>.ID]) in ids.map(SplitDropPayload.init(id:)) }.dragConfiguration(.movesWithinApp).onDragSessionUpdated { session in drag.follow(session) }.dropDestination(
            for: SplitDropPayload<WorkbenchTab<Document>>.self, isEnabled: drag.isUnderway
        ) { payloads, session in
            let ids = payloads.map(\.id)
            let local = session.localSession?.draggedItemIDs(for: WorkbenchTab<Document>.ID.self)
            insert(ids, in: pane, at: ids == local ? destination(of: ids, over: session, in: group, centers: centers.wrappedValue) : nil)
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
            let lost = focusedTabControl.flatMap { previous.contains($0.id) && !current.contains($0.id) ? $0.id : nil }
            focusedTabControl = lost.map { RovingFocus.reconcile(in: current, current: $0, previousOrder: previous).map(TabControlFocus.tab) } ?? focusedTabControl
        }
    }

    private func tabButton(
        _ tab: WorkbenchTab<Document>, in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor], isSelected: Bool, isActivePane: Bool
    ) -> some View {
        let panel = panels[tab.id] ?? .untitled
        let closeTitle = panel.closeTitle
        let pinned = panel.isPinned
        let isClosing = window.isClosing(tab.id)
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
        let label = WorkbenchPaneLabel(panel: panel, spacing: metrics.labelSpacing, isPreview: tab.kind == .preview).padding(.leading, inset).padding(.trailing, trailing).padding(
            .vertical, metrics.verticalPadding?.nonnegativeFinite ?? theme.spacing.xs
        ).contentShape(tabShape)
        let button = Button {
            select(tab.id, in: pane)
        } label: {
            label
        }.buttonStyle(.plain).focused($focusedTabControl, equals: .tab(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: tabShape).simultaneousGesture(
            TapGesture(count: 2).onEnded { layout = layout.settingKind(.regular, of: tab.id, in: pane) }, isEnabled: tab.kind == .preview
        ).accessibilityAddTraits(traits).accessibilityActions { (isClosing ? nil : onClose).map { Button(closeTitle, action: $0) } }
        let closeButton = onClose.map { action in
            Button(action: action) { theme.symbols.close.resolved.image.accessibilityLabel(Text(closeTitle)).frame(width: closeWidth).frame(maxHeight: .infinity).contentShape(.rect) }.buttonStyle(
                .plain
            ).focused($focusedTabControl, equals: .close(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isCloseFocused, tier: .capsule).disabled(isClosing)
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
        onClose.map { Button(LocalizedStringResource.closeTab, action: $0).disabled(window.isClosing(tab.id)) }
        others.isEmpty ? nil : Button(LocalizedStringResource.closeOtherTabs) { window.requestClose(others, closing) }
        following.isEmpty ? nil : Button(LocalizedStringResource.closeTabsToTheRight) { window.requestClose(following, closing) }
        Divider()
        Button(tab.kind == .pinned ? LocalizedStringResource.unpinTab : LocalizedStringResource.pinTab) { layout = layout.settingKind(tab.kind == .pinned ? .regular : .pinned, of: tab.id, in: pane) }
        tab.kind == .preview ? Button(LocalizedStringResource.keepTab) { layout = layout.settingKind(.regular, of: tab.id, in: pane) } : nil
        panes.isEmpty && placements.isEmpty
            ? nil
            : Menu(LocalizedStringResource.moveTab) {
                ForEach(panes, id: \.self) { target in Button(title(target)) { move(tab.id, to: .group(target)) } }
                newPane.map { newPane in
                    ForEach(placements, id: \.self) { placement in
                        Button(placement.titles.split) { move(tab.id, to: .split(newPane(), beside: pane, placement: placement, ratio: configuration.splitRatio)) }
                    }
                }
            }
    }

    private func destination(
        of ids: [WorkbenchTab<Document>.ID], over session: DropSession, in group: WorkbenchTabGroup<Document>, centers: [WorkbenchTab<Document>.ID: CGFloat]
    ) -> ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination? {
        switch (ids.first, session.reorderDestination(for: WorkbenchTab<Document>.self)) {
        case (nil, _): return nil
        case (.some, _) where ids.count != Set(ids).count || ids.contains(where: { layout.owner(of: $0) == nil }): return nil
        case (.some, let destination?): return destination.position == .end || group.ids.contains { destination.position == .before($0) } ? destination : nil
        case (.some, nil) where ids.allSatisfy({ group[$0] == nil }):
            let next = group.ids.first(centeredPast: session.location.x, in: layoutDirection) { centers[$0] }
            return .init(position: next.map { .before($0) } ?? .end)
        case (.some, nil): return nil
        }
    }

    private func insert(_ ids: [WorkbenchTab<Document>.ID], in pane: Pane, at destination: ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination?) {
        let next = destination.map { destination in layout.moving(ids, into: pane, before: layout.groups[pane]?.ids.first { destination.position == .before($0) }, allowsSplit: permitsSplit) }
        show(next, focusing: ids.contains { focusedTabControl == .tab($0) } ? nil : ids.last)
    }

    @CommandBuilder private func commands(in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> [Command] {
        let target = Target(pane: pane, occurrence: group.selected.flatMap { window.occurrence(of: $0.id) })
        selectionCommands(in: pane, group: group, panels: panels).map { $0.targeting(target) }
        configuration.command(.reopenClosedTab, in: theme.symbols, isEnabled: !layout.closed.isEmpty) { show(layout.reopening(ratio: configuration.splitRatio, allowsSplit: permitsSplit)) }.targeting(
            layout.closed.last?.occurrence)
        openTab.map { open in configuration.command(.newTab, in: theme.symbols) { open(pane) }.targeting(pane) }
    }

    @CommandBuilder private func selectionCommands(in pane: Pane, group: WorkbenchTabGroup<Document>, panels: [WorkbenchTab<Document>.ID: WorkbenchPaneDescriptor]) -> [Command] {
        let selected = group.selected
        let others = selected.map { tab in group.closable(besides: tab.id, panels: panels).map(\.id) } ?? []
        let isClosable = selected.map { tab in !tab.isPinned(in: panels) && !window.isClosing(tab.id) } ?? false
        configuration.command(.closeTab, in: theme.symbols, isEnabled: isClosable) { await window.close(selected?.id, closing) }
        configuration.command(.closeOtherTabs, in: theme.symbols, alternate: .init(of: configuration.id(of: .closeTab)), isEnabled: !others.isEmpty) {
            await window.close(others.compactMap(window.occurrence), closing)
        }
        directedCommands(.back, in: pane, group: group, moving: .moveTabBackward, going: .goBackInTabs, selecting: .previousTab)
        directedCommands(.forward, in: pane, group: group, moving: .moveTabForward, going: .goForwardInTabs, selecting: .nextTab)
    }

    @CommandBuilder private func directedCommands(
        _ direction: NavigationDirection, in pane: Pane, group: WorkbenchTabGroup<Document>, moving move: WorkbenchCommand, going go: WorkbenchCommand, selecting select: WorkbenchCommand
    ) -> [Command] {
        configuration.command(move, in: theme.symbols, isEnabled: group.shift(direction) != nil) { shift(direction, in: pane) }
        configuration.command(go, in: theme.symbols, isEnabled: group.stepping(direction) != nil) { show(layout.stepping(direction, in: pane, allowsSplit: permitsSplit)) }
        configuration.command(select, in: theme.symbols, isEnabled: group.ids.count > 1) {
            self.select(FocusTrap.nextTarget(in: layout.groups[pane]?.ids ?? [], current: layout.groups[pane]?.selected?.id, backward: direction == .back), in: pane)
        }
    }

    // --- [LAYOUT]

    private var closing: WorkbenchWindow<WorkbenchTab<Document>.ID, Document>.Closing { .init(overlays: overlays, remainsOpen: { layout.owner(of: $0) != nil }, commit: finishClosing) }

    private func select(_ id: WorkbenchTab<Document>.ID?, in pane: Pane) {
        let tab = id.flatMap { layout.groups[pane]?[$0]?.id }
        let next = tab.map { layout.selecting($0, in: pane, allowsSplit: permitsSplit) } ?? layout
        let isSelected = next == layout
        $layout.commit(next)
        mounts.requestFocus(layout == next && next.window.activePane == pane ? tab : nil, alreadySelected: isSelected)
    }

    private func shift(_ direction: NavigationDirection, in pane: Pane) {
        let target = layout.groups[pane]?.shift(direction)
        show(target.map { layout.moving($0.tab, to: .group(pane, before: $0.before), allowsSplit: permitsSplit) }, focusing: target?.tab)
    }

    private func move(_ id: WorkbenchTab<Document>.ID, to target: WorkbenchTabLayout<Pane, Document>.Destination) { show(layout.moving(id, to: target, allowsSplit: permitsSplit), focusing: id) }
    private func restore(_ step: (inout History<WorkbenchTabLayout<Pane, Document>.Arrangement>) -> Bool) { show(step(&history) ? layout.restoring(history.current) : nil) }
    private func show(_ next: WorkbenchTabLayout<Pane, Document>?) { show(next, focusing: next?.activeTab?.id) }

    private func show(_ next: WorkbenchTabLayout<Pane, Document>?, focusing tab: WorkbenchTab<Document>.ID?) {
        let isMoved = next != nil && next != layout
        $layout.commit(next ?? layout)
        mounts.requestFocus(isMoved && layout == next ? tab : nil)
    }

    private func finishClosing(_ id: WorkbenchTab<Document>.ID) {
        let owner = layout.owner(of: id)?.pane
        let wasActive = layout.activeTab?.id == id
        $layout.commit(owner.map { layout.closing(id, in: $0, remembering: closedTabLimit) } ?? layout)
        mounts.requestFocus(wasActive && layout.owner(of: id) == nil ? owner.flatMap { layout.groups[$0]?.selected?.id } : nil)
    }
}

private final class WorkbenchTabMount: NSHostingView<HostedContent<Subview>> {
    fileprivate weak var responder: NSView?
    fileprivate var slot: WorkbenchTabSlotView? { (unsafe superview) as? WorkbenchTabSlotView }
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
        switch hosts.removeValue(forKey: slot.id) {
        case let entry? where entry.document == slot.document:
            hosts[slot.id] = entry
            entry.mount.update(slot.content, environment: environment, transaction: transaction)
            return entry.mount
        case let replaced:
            replaced?.mount.slot?.close()
            let mount = WorkbenchTabMount(rootView: HostedContent(slot.content, environment: environment))
            mount.sizingOptions = []
            mount.sceneBridgingOptions = []
            mount.autoresizingMask = [.width, .height]
            hosts[slot.id] = Entry(document: slot.document, mount: mount)
            prune(keeping: slot.id)
            return mount
        }
    }

    fileprivate func bridge(_ options: NSHostingSceneBridgingOptions, to mount: WorkbenchTabMount, isActive: Bool) {
        let bridged = isActive ? options : []
        hosts.values.filter { isActive || $0.mount === mount }.forEach { entry in entry.mount.assign(entry.mount === mount ? bridged : [], to: \.sceneBridgingOptions) }
    }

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
            entry.mount.slot?.detach()
            hosts.removeValue(forKey: id)
        }
        preferredFocus = preferredFocus.flatMap { ids.contains($0) ? $0 : nil }
        prune()
    }

    // --- [FOCUS]

    func requestFocus(_ id: ID?, alreadySelected: Bool = false) {
        preferredFocus = id ?? preferredFocus
        hosts.filter { alreadySelected && $0.key == id }.forEach { id, entry in entry.mount.slot?.requestFocus { [weak self] in self?.resolveFocus(id) } }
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
        host = host === next ? host : adopting(next)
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

    func scheduleFocus() {
        switch onFocus {
        case nil where !inheritsFocus: focusTask.take()?.cancel()
        case .some, nil: focusTask = focusTask ?? Task.queued { [weak self] in self?.resolveFocus() }
        }
    }

    func focusContent(in window: NSWindow) -> Bool {
        host.map { mount in
            FocusTrap.containsResponder(window.firstResponder, inside: mount) || FocusTrap.restoreResponder(mount.responder, inside: mount, in: window)
                || FocusTrap.focusInitialTarget(inside: mount, in: window)
        } ?? false
    }

    fileprivate func detach() {
        let detached = host.take()
        let responder = FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder)
        let isInside = detached.flatMap { mount in responder.map { $0 === mount || $0.isDescendant(of: mount) } } == true
        focusTask.take()?.cancel()
        (inheritsFocus, onFocus) = (false, nil)
        detached?.responder = isInside ? responder : detached?.responder
        detached?.assign([], to: \.sceneBridgingOptions)
        detached?.removeFromSuperview()
    }

    fileprivate func close() {
        detach()
        onDetach?()
    }

    private func adopting(_ next: WorkbenchTabMount) -> WorkbenchTabMount {
        let hadFocus = FocusTrap.containsResponder((unsafe window)?.firstResponder, inside: self)
        detach()
        next.slot?.detach()
        inheritsFocus = hadFocus
        next.frame = bounds
        addSubview(next)
        onDetach?()
        return next
    }

    private func resolveFocus() {
        let isFocused = FocusTrap.inputWindow(for: self).map(focusContent) == true
        let answer = isFocused ? onFocus.take() : nil
        (focusTask, inheritsFocus) = (nil, inheritsFocus && !isFocused)
        answer?()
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
        let options = context.environment.workbenchConfiguration.sceneBridging
        var environment = context.environment
        environment.workbenchConfiguration.sceneBridging = []
        view.onDetach = { [weak mounts] in mounts?.prune() }
        let host = mounts.host(self, environment: environment, transaction: context.transaction)
        let onFocus: @MainActor () -> Void = { [weak mounts, id] in mounts?.resolveFocus(id) }
        view.mount(host, onFocus: activates && mounts.preferredFocus == id ? onFocus : nil)
        mounts.bridge(options, to: host, isActive: activates)
    }

    static func dismantleNSView(_ view: WorkbenchTabSlotView, coordinator _: Void) { view.close() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchTabID: UUID? }
