internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
internal import Keyboard
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class WorkbenchTabMount {
    let view: NSHostingView<HostedContent<Subview>>
    weak var responder: NSView?
    weak var slot: WorkbenchTabSlotView?

    init(_ content: HostedContent<Subview>) {
        view = NSHostingView(rootView: content)
        view.sizingOptions = []
        view.autoresizingMask = [.width, .height]
    }
}

@MainActor private final class WorkbenchTabMounts<ID: Hashable & Sendable> {
    var detachedLimit = 0
    private var hosts: OrderedDictionary<ID, WorkbenchTabMount> = [:]
    private(set) var preferredFocus: ID?

    func host(for id: ID, content: Subview, environment: EnvironmentValues, transaction: Transaction) -> WorkbenchTabMount {
        switch hosts.index(forKey: id) {
        case let index?:
            let existing = hosts.values[index]
            hosts.moveSubrange(index...index, to: hosts.count)
            existing.view.update(content, environment: environment, transaction: transaction)
            return existing
        case nil:
            let host = WorkbenchTabMount(HostedContent(content, environment: environment))
            hosts[id] = host
            pruneDetached(keeping: [id])
            return host
        }
    }

    func bridge(_ options: NSHostingSceneBridgingOptions, from mount: WorkbenchTabMount) {
        hosts.values.filter { other in other !== mount && !other.view.sceneBridgingOptions.isEmpty }.forEach { other in other.view.sceneBridgingOptions = [] }
        switch mount.view.sceneBridgingOptions == options {
        case false: mount.view.sceneBridgingOptions = options
        case true: ()
        }
    }

    func pruneDetached(keeping active: Set<ID>) {
        let detached = hosts.elements.compactMap { id, mount in mount.slot == nil && !active.contains(id) ? id : nil }
        let overflow = max(0, detached.count - detachedLimit)
        detached.prefix(overflow).forEach { id in hosts.removeValue(forKey: id) }
    }

    func retain(_ ids: Set<ID>) {
        hosts.elements.filter { id, _ in !ids.contains(id) }.forEach { _, mount in mount.slot?.detach() }
        hosts.removeAll { id, _ in !ids.contains(id) }
        preferredFocus = preferredFocus.flatMap { ids.contains($0) ? $0 : nil }
    }

    func requestFocus(_ id: ID, alreadySelected: Bool = false) {
        preferredFocus = id
        switch alreadySelected {
        case true: hosts[id]?.slot?.requestFocus { [weak self] in self?.resolveFocus(id) }
        case false: ()
        }
    }

    func resolveFocus(_ id: ID) { preferredFocus = preferredFocus == id ? nil : preferredFocus }
}

@MainActor final class WorkbenchTabSlotView: NSView {
    private var host: WorkbenchTabMount?
    private var inheritsFocus = false
    private var focusTask: Task<Void, Never>?
    private var onFocus: (@MainActor () -> Void)?

    isolated deinit { focusTask?.cancel() }

    fileprivate func mount(_ next: WorkbenchTabMount, onFocus: (@MainActor () -> Void)?) {
        switch host === next {
        case false:
            let hadFocus = FocusTrap.containsResponder((unsafe window)?.firstResponder, inside: self)
            detach()
            next.slot?.detach()
            inheritsFocus = hadFocus
            next.view.frame = bounds
            addSubview(next.view)
            host = next
            next.slot = self
        case true: ()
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

    func scheduleFocus() {
        switch (focusTask, inheritsFocus, onFocus) {
        case (nil, true, _), (nil, false, .some): focusTask = Task { @MainActor [weak self] in self?.resolveFocus() }
        default: break
        }
    }

    private func resolveFocus() {
        defer { focusTask = nil }
        switch unsafe window {
        case let window? where (inheritsFocus || onFocus != nil) && window.isKeyWindow && window.attachedSheet == nil && !isHiddenOrHasHiddenAncestor && !bounds.isEmpty && focusContent(in: window):
            inheritsFocus = false
            onFocus?()
            onFocus = nil
        default: break
        }
    }

    func focusContent(in window: NSWindow) -> Bool {
        host.map { mount in
            FocusTrap.containsResponder(window.firstResponder, inside: mount.view) || FocusTrap.restoreResponder(mount.responder, inside: mount.view, in: window)
                || FocusTrap.focusInitialTarget(inside: mount.view, in: window)
        } ?? false
    }

    fileprivate func detach() {
        focusTask.take()?.cancel()
        switch host {
        case let host?:
            switch FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder) {
            case let view? where view === host.view || view.isDescendant(of: host.view): host.responder = view
            default: break
            }
            host.view.removeFromSuperview()
            host.view.sceneBridgingOptions = []
            host.slot = nil
        case nil: break
        }
        host = nil
        inheritsFocus = false
        onFocus = nil
    }
}

private struct WorkbenchTabSlot<ID: Hashable & Sendable>: NSViewRepresentable {
    let id: ID
    let content: Subview
    let mounts: WorkbenchTabMounts<ID>
    let activates: Bool

    func makeNSView(context _: Context) -> WorkbenchTabSlotView { WorkbenchTabSlotView() }

    func updateNSView(_ view: WorkbenchTabSlotView, context: Context) {
        var environment = context.environment
        environment.workbenchSceneBridging = []
        mounts.detachedLimit = environment.workbenchRetainedTabs
        let host = mounts.host(for: id, content: content, environment: environment, transaction: context.transaction)
        let wantsFocus = activates && mounts.preferredFocus == id
        let onFocus: @MainActor () -> Void = { [weak mounts] in mounts?.resolveFocus(id) }
        view.mount(host, onFocus: wantsFocus ? onFocus : nil)
        switch activates {
        case true: mounts.bridge(context.environment.workbenchSceneBridging, from: host)
        case false: ()
        }
    }

    static func dismantleNSView(_ view: WorkbenchTabSlotView, coordinator _: Void) { view.detach() }
}

@MainActor private final class TabCenters<ID: Hashable> { var values: [ID: CGFloat] = [:] }

private struct TabCloseOverlay<Close: View>: ViewModifier {
    let isEngaged: Bool
    let close: Close?

    @Environment(\.workbenchMetrics) private var metrics
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) { close.opacity(metrics.tabCloseVisibility == .always || isEngaged || isHovered ? 1 : 0) }.onHoverIntent { isHovered = $0 }
    }
}

public struct TabbedWorkbench<Pane: Hashable & Sendable, Document: Hashable & Sendable, Content: View>: View {
    private enum TabControlFocus: Hashable {
        case tab(WorkbenchTab<Document>.ID)
        case close(WorkbenchTab<Document>.ID)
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
    @Environment(\.workbenchMetrics) private var metrics
    @State private var window = WorkbenchWindow<WorkbenchTab<Document>.ID>()
    @State private var mounts = WorkbenchTabMounts<WorkbenchTab<Document>.ID>()
    @State private var centers = TabCenters<WorkbenchTab<Document>.ID>()
    @State private var isDraggingTab = false
    @State private var closing: Set<WorkbenchTab<Document>.ID> = []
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
        let panes = layout.window.tree.leaves
        let tabs = layout.groups.values.flatMap(\.tabs)
        let visibleTabIDs = Set(layout.window.tree.visiblePanes.compactMap { pane in layout.groups[pane]?.selected?.id })
        let selected = layout.window.activePane.flatMap { layout.groups[$0]?.selected?.id }
        let declared = ForEach(tabs) { tab in
            content(tab).environment(\.commandScopeDepth, tab.id == selected ? commandScopeDepth.map { $0 + 2 } : nil).containerValue(\.workbenchTabID, tab.id.rawValue)
        }
        return Group(subviews: declared) { children in mounted(children, panes: panes) }.observeWindow(onChange: { window.window = $0 }).onChange(of: Set(tabs.map(\.id)), initial: true) { _, ids in
            mounts.retain(ids)
        }.onChange(of: visibleTabIDs, initial: true) { _, visible in mounts.pruneDetached(keeping: visible) }.onChange(of: layout.arrangement, initial: true) { _, arrangement in
            switch history.current.holdsTheTabs(of: arrangement) {
            case true: history.commit(arrangement)
            case false: history.amend(arrangement)
            }
        }
    }

    private func mounted(_ children: SubviewsCollection, panes: [Pane]) -> some View {
        let entries = Dictionary(children.compactMap { child in child.containerValues.workbenchTabID.map { (WorkbenchTab<Document>.ID($0), child) } }, uniquingKeysWith: { first, _ in first })
        let state = Binding(get: { layout.window }, set: { layout = layout.replacingWindow($0) })
        window.panels = entries.compactMapValues(\.containerValues.workbenchPanel)
        return Workbench(state, panes: Array(OrderedSet(panes + layout.groups.keys))) { pane in groupView(pane, entries: entries) }.allowsSplit(permitsSplit).layoutSteps(
            undo: history.canUndo ? { @MainActor in restore { $0.undo() } } : nil, redo: history.canRedo ? { @MainActor in restore { $0.redo() } } : nil)
    }

    private func groupView(_ pane: Pane, entries: [WorkbenchTab<Document>.ID: Subview]) -> some View {
        let group = layout.groups[pane] ?? WorkbenchTabGroup()
        let active = layout.window.activePane == pane
        return VStack(spacing: 0) {
            tabBar(of: pane, group: group, entries: entries, isActivePane: active)
            Group {
                switch group.selected.flatMap({ tab in entries[tab.id].map { (id: tab.id, view: $0) } }) {
                case let selected?: WorkbenchTabSlot(id: selected.id, content: selected.view, mounts: mounts, activates: active)
                case nil: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).modifier(
                WorkbenchZoneDrop<WorkbenchTab<Document>>(
                    isEnabled: isDraggingTab, validate: { tab, edge in layout.owner(of: tab) != nil && edge.map { newPane != nil && permitsSplit(pane, $0) } ?? true },
                    perform: { tab, edge in
                        isDraggingTab = false
                        switch (edge, newPane) {
                        case (let placement?, let newPane?): move(tab, to: .split(newPane(), beside: pane, placement: placement))
                        case (.some, nil), (nil, _): move(tab, to: .group(pane))
                        }
                    }))
        }.panel(title(pane)).commands(LocalizedStringResource("Tabs", bundle: .module), placement: .after(.saveItem)) {
            commands(in: pane, group: group, panel: group.selected.flatMap { tab in entries[tab.id]?.containerValues.workbenchPanel })
        }
    }

    private func tabBar(of pane: Pane, group: WorkbenchTabGroup<Document>, entries: [WorkbenchTab<Document>.ID: Subview], isActivePane: Bool) -> some View {
        let padding = metrics.tabBarHorizontalPadding ?? theme.spacing.xs
        let tabs = HStack(spacing: metrics.tabSpacing ?? theme.spacing.xxs) {
            ForEach(group.tabs) { tab in
                tabButton(tab, in: pane, group: group, panel: entries[tab.id]?.containerValues.workbenchPanel, isSelected: group.selected?.id == tab.id, isActivePane: isActivePane).onGeometryChange(
                    for: CGFloat.self
                ) { [pane] proxy in
                    proxy.frame(in: .named(pane)).midX
                } action: { center in
                    centers.values[tab.id] = center
                }.reorderItem(tab.id)
            }.reorderable()
            openTab.map { open in IconButton(LocalizedStringResource("New Tab", bundle: .module), systemImage: "plus") { open(pane) } }
        }
        let row = ZStack(alignment: .leading) {
            Color.clear.frame(height: 0).containerRelativeFrame(.horizontal) { width, _ in max(0, width - 2 * padding) }
            tabs
        }.background { Color.clear.contentShape(.rect).onTapGesture(count: 2) { openTab?(pane) } }.coordinateSpace(.named(pane))
        let reordered = row.reorders(group.tabs, along: .horizontal) { ids, destination in insert(ids, in: pane, at: destination) }.dragContainer(for: SplitDropPayload<WorkbenchTab<Document>>.self) {
            (ids: [WorkbenchTab<Document>.ID]) in ids.map(SplitDropPayload.init(id:))
        }.dragConfiguration(.movesWithinApp).onDragSessionUpdated { session in $isDraggingTab.commit(session.isUnderway(after: isDraggingTab)) }.dropDestination(
            for: SplitDropPayload<WorkbenchTab<Document>>.self, isEnabled: isDraggingTab
        ) { payloads, session in
            let ids = payloads.map(\.id)
            switch destination(of: ids, over: session, in: group) {
            case let destination?: insert(ids, in: pane, at: destination)
            case nil: isDraggingTab = false
            }
        }.dropConfiguration { session in
            destination(of: session.localSession?.draggedItemIDs(for: WorkbenchTab<Document>.ID.self) ?? [], over: session, in: group).map { DropConfiguration(operation: .move, destination: $0) }
                ?? DropConfiguration(operation: .forbidden)
        }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                reordered.padding(.horizontal, padding).onRovingMoveCommand(axes: .horizontal) { delta in
                    let ids = group.tabs.map(\.id)
                    let current: WorkbenchTab<Document>.ID? =
                        switch focusedTabControl {
                        case .tab(let id), .close(let id): ids.contains(id) ? id : group.selected?.id
                        case nil: group.selected?.id
                        }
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
                }.onChange(of: group.tabs.map(\.id)) { previous, current in
                    centers.values = centers.values.filter { id, _ in layout.owner(of: id) != nil }
                    switch focusedTabControl {
                    case .tab(let id) where !current.contains(id) && previous.contains(id):
                        focusedTabControl = RovingFocus.reconcile(in: current, current: id, previousOrder: previous).map(TabControlFocus.tab)
                    case .close(let id) where !current.contains(id) && previous.contains(id):
                        focusedTabControl = RovingFocus.reconcile(in: current, current: id, previousOrder: previous).map(TabControlFocus.tab)
                    default: break
                    }
                }
            }.scrollIndicators(.hidden).onChange(of: group.selected?.id, initial: true) { _, selected in
                switch selected {
                case let id?: proxy.scrollTo(id)
                case nil: break
                }
            }
        }.surface(.material(.bar), in: Rectangle())
    }

    private func tabButton(_ tab: WorkbenchTab<Document>, in pane: Pane, group: WorkbenchTabGroup<Document>, panel: PanelDescriptor?, isSelected: Bool, isActivePane: Bool) -> some View {
        let panel = panel ?? PanelDescriptor(title: "\(String(describing: tab.document))")
        let closeTitle = PanelDescriptor.closeTitle(panel.title)
        let pinned = tab.kind == .pinned || panel.isPinned
        let isFocused = focusedTabControl == .tab(tab.id)
        let isCloseFocused = focusedTabControl == .close(tab.id)
        let isTabActive = isSelected && isActivePane && appearsActive
        let tabShape = metrics.tabCornerRadius.map { radius in ConcentricRectangle(corners: .fixed(radius), isUniform: true) } ?? theme.surfaceShape(.control)
        let inset = metrics.tabHorizontalPadding ?? theme.spacing.sm
        let closeSpace = (metrics.tabContentSpacing ?? theme.spacing.sm) + theme.spacing.xl
        let closes: @MainActor () -> Void = { Task { await close(tab.id) } }
        let (pin, trailing, onClose): (Image?, CGFloat, (@MainActor () -> Void)?) = pinned ? (Image(systemName: "pin.fill"), inset, nil) : (nil, closeSpace, closes)
        let selection = theme.colors.selected.swiftUIColor.opacity(isActivePane && appearsActive ? 1 : theme.controls.inactiveOpacity)
        let (traits, fill): (AccessibilityTraits, SwiftUI::Color) = isSelected ? (.isSelected, selection) : ([], .clear)
        let label = HStack(spacing: metrics.tabLabelSpacing ?? theme.spacing.xs) {
            PanelLabel(panel: panel, spacing: metrics.tabLabelSpacing, isPreview: tab.kind == .preview)
            pin.map { $0.accessibilityLabel(Text("Pinned", bundle: .module)) }
        }.padding(.leading, inset).padding(.trailing, trailing).padding(.vertical, metrics.tabVerticalPadding ?? theme.spacing.xs).contentShape(tabShape)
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
            ).focused($focusedTabControl, equals: .close(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: isCloseFocused, tier: .pill).disabled(closing.contains(tab.id))
        }
        return button.modifier(TabCloseOverlay(isEngaged: isSelected || isFocused || isCloseFocused, close: closeButton)).font(theme.typography.caption).foregroundStyle(
            isTabActive ? theme.colors.primary : theme.colors.secondary
        ).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity).background(fill, in: tabShape).contextMenu { tabMenu(tab, in: pane, group: group, onClose: onClose) }
    }

    @ContentBuilder private func tabMenu(_ tab: WorkbenchTab<Document>, in pane: Pane, group: WorkbenchTabGroup<Document>, onClose: (@MainActor () -> Void)?) -> some View {
        let others = group.closable(besides: tab.id)
        let following = group.closable(besides: tab.id, following: true)
        let panes = layout.window.tree.leaves.filter { $0 != pane }
        let placements = newPane == nil ? [] : Edge.sides.filter { permitsSplit(pane, $0) }
        onClose.map { Button(LocalizedStringResource("Close Tab", bundle: .module), action: $0) }
        others.isEmpty ? nil : Button(LocalizedStringResource("Close Other Tabs", bundle: .module)) { Task { await close(others[...]) } }
        following.isEmpty ? nil : Button(LocalizedStringResource("Close Tabs to the Right", bundle: .module)) { Task { await close(following[...]) } }
        Divider()
        Button(tab.kind == .pinned ? LocalizedStringResource("Unpin Tab", bundle: .module) : LocalizedStringResource("Pin Tab", bundle: .module)) {
            layout = layout.settingKind(tab.kind == .pinned ? .regular : .pinned, of: tab.id, in: pane)
        }
        tab.kind == .preview ? Button(LocalizedStringResource("Keep Tab", bundle: .module)) { layout = layout.settingKind(.regular, of: tab.id, in: pane) } : nil
        panes.isEmpty && placements.isEmpty
            ? nil
            : Menu(LocalizedStringResource("Move Tab", bundle: .module)) {
                ForEach(panes, id: \.self) { target in Button(title(target)) { move(tab.id, to: .group(target)) } }
                newPane.map { newPane in ForEach(placements, id: \.self) { placement in Button(placement.titles.split) { move(tab.id, to: .split(newPane(), beside: pane, placement: placement)) } } }
            }
    }

    private func destination(
        of ids: [WorkbenchTab<Document>.ID], over session: DropSession, in group: WorkbenchTabGroup<Document>
    ) -> ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination? {
        let reported: ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination? = session.reorderDestination(for: WorkbenchTab<Document>.self)
        let next = group.tabs.first(centeredPast: session.location.x, in: layoutDirection) { tab in centers.values[tab.id] }?.id
        let pointed = ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination(position: next.map { .before($0) } ?? .end)
        let owners = ids.compactMap { id in layout.owner(of: id) }
        let isOurs = !ids.isEmpty && owners.count == ids.count
        let arrives = ids.allSatisfy { id in group[id] == nil }
        return isOurs ? reported ?? (arrives ? pointed : nil) : nil
    }

    private func insert(_ ids: [WorkbenchTab<Document>.ID], in pane: Pane, at destination: ReorderDifference<WorkbenchTab<Document>.ID, ReorderableSingleCollectionIdentifier>.Destination) {
        let anchor: WorkbenchTab<Document>.ID? =
            switch destination.position {
            case .before(let id): id
            case .end: nil
            }
        isDraggingTab = false
        ids.forEach { id in move(id, to: .group(pane, before: anchor)) }
        ids.filter { id in focusedTabControl == .tab(id) }.forEach { id in mounts.resolveFocus(id) }
    }

    private func commands(in pane: Pane, group: WorkbenchTabGroup<Document>, panel: PanelDescriptor?) -> [Command] {
        let ids = group.tabs.map(\.id)
        let others = group.selected.map { group.closable(besides: $0.id) } ?? []
        let opens = openTab.map { open in [Command("interface.workbench.tabs.new", LocalizedStringResource("New Tab", bundle: .module), systemImage: "plus", shortcuts: [.key("t")]) { open(pane) }] }
        let tabs: [Command] = [
            Command(
                "interface.workbench.tabs.close", LocalizedStringResource("Close Tab", bundle: .module), systemImage: "xmark", shortcuts: [.key("w")],
                isEnabled: group.selected.map { tab in tab.kind != .pinned && panel?.isPinned != true && !closing.contains(tab.id) } ?? false
            ) {
                switch group.selected {
                case let tab?: await close(tab.id)
                case nil: break
                }
            },
            Command(
                "interface.workbench.tabs.close-others", LocalizedStringResource("Close Other Tabs", bundle: .module), shortcuts: [.key("w", modifiers: [.command, .option])],
                alternate: .init(of: "interface.workbench.tabs.close"), isEnabled: !others.isEmpty
            ) { await close(others[...]) },
            Command(
                "interface.workbench.tabs.reopen", LocalizedStringResource("Reopen Closed Tab", bundle: .module), shortcuts: [.key("t", modifiers: [.command, .shift])],
                isEnabled: !layout.closed.isEmpty
            ) {
                switch layout.reopening() {
                case let reopened?: show(reopened)
                case nil: break
                }
            },
            Command("interface.workbench.tabs.move-backward", LocalizedStringResource("Move Tab Backward", bundle: .module), isEnabled: group.selected.map { $0.id != ids.first } ?? false) {
                switch ids.adjacentPairs().first(where: { $0.1 == group.selected?.id }) {
                case (let previous, let id)?: move(id, to: .group(pane, before: previous))
                case nil: break
                }
            },
            Command("interface.workbench.tabs.move-forward", LocalizedStringResource("Move Tab Forward", bundle: .module), isEnabled: group.selected.map { $0.id != ids.last } ?? false) {
                switch group.selected?.id {
                case let id?: move(id, to: .group(pane, before: ids.drop { $0 != id }.dropFirst(2).first))
                case nil: break
                }
            }, Command("interface.workbench.tabs.back", LocalizedStringResource("Go Back in Tabs", bundle: .module), isEnabled: group.stepping(.back) != nil) { step(.back, in: pane) },
            Command("interface.workbench.tabs.forward", LocalizedStringResource("Go Forward in Tabs", bundle: .module), isEnabled: group.stepping(.forward) != nil) { step(.forward, in: pane) },
            Command(
                "interface.workbench.tabs.previous", LocalizedStringResource("Previous Tab", bundle: .module),
                shortcuts: [.key(.tab, modifiers: [.control, .shift]), .physical(PhysicalShortcut(SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.control, .shift])))],
                isEnabled: group.tabs.count > 1
            ) {
                switch FocusTrap.nextTarget(in: group.tabs.map(\.id), current: group.selected?.id, backward: true) {
                case let id?: select(id, in: pane)
                case nil: break
                }
            },
            Command("interface.workbench.tabs.next", LocalizedStringResource("Next Tab", bundle: .module), shortcuts: [.key(.tab, modifiers: .control)], isEnabled: group.tabs.count > 1) {
                switch FocusTrap.nextTarget(in: group.tabs.map(\.id), current: group.selected?.id, backward: false) {
                case let id?: select(id, in: pane)
                case nil: break
                }
            }
        ]
        return (tabs + (opens ?? [])).map { $0.targeting(group.selected?.id) }
    }

    // --- [LAYOUT]

    private func select(_ id: WorkbenchTab<Document>.ID, in pane: Pane) {
        switch layout.groups[pane]?[id] {
        case .some:
            let next = layout.selecting(id, in: pane)
            mounts.requestFocus(id, alreadySelected: next == layout)
            layout = next
        case nil: break
        }
    }

    private func step(_ direction: NavigationDirection, in pane: Pane) {
        switch layout.stepping(direction, in: pane) {
        case let next?:
            switch next.groups[pane]?.selected {
            case let tab?: mounts.requestFocus(tab.id)
            case nil: break
            }
            layout = next
        case nil: break
        }
    }

    private func move(_ id: WorkbenchTab<Document>.ID, to target: WorkbenchTabLayout<Pane, Document>.Destination) {
        let next = layout.moving(id, to: target, allowsSplit: permitsSplit)
        switch next == layout {
        case false:
            mounts.requestFocus(id)
            layout = next
        case true: ()
        }
    }

    private func restore(_ step: (inout History<WorkbenchTabLayout<Pane, Document>.Arrangement>) -> Bool) {
        switch step(&history) {
        case true: show(layout.restoring(history.current))
        case false: break
        }
    }

    private func show(_ next: WorkbenchTabLayout<Pane, Document>) {
        switch next.window.activePane.flatMap({ next.groups[$0]?.selected?.id }) {
        case let tab?: mounts.requestFocus(tab)
        case nil: break
        }
        layout = next
    }

    private func close(_ tabs: ArraySlice<WorkbenchTab<Document>>) async {
        switch tabs.first {
        case let tab?:
            switch await close(tab.id) {
            case true: await close(tabs.dropFirst())
            case false: break
            }
        case nil: break
        }
    }

    @discardableResult private func close(_ id: WorkbenchTab<Document>.ID) async -> Bool {
        switch (layout.owner(of: id).flatMap { layout.groups[$0]?[id] }?.kind, closing.contains(id)) {
        case (.regular, false), (.preview, false):
            closing.insert(id)
            defer { closing.remove(id) }
            switch (await window.permitsClose(id, overlays: overlays), layout.owner(of: id)) {
            case (true, let owner?):
                let next = layout.closing(id, in: owner)
                switch next.groups[owner]?.selected?.id {
                case let successor? where layout.window.activePane == owner && layout.groups[owner]?.selected?.id == id && successor != id: mounts.requestFocus(successor)
                default: break
                }
                layout = next
                return true
            case (true, nil): return true
            case (false, _): return false
            }
        case (nil, _): return true
        case (.pinned, _), (_, true): return false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchTabID: UUID? }
