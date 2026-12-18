internal import AppKit
public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchTabID: UUID? }

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class WorkbenchTabMounts {
    @MainActor final class Mount {
        let view: NSHostingView<ScopedHostedContent<Subview>>
        weak var responder: NSView?
        weak var slot: WorkbenchTabSlotView?

        init(content: ScopedHostedContent<Subview>) {
            view = NSHostingView(rootView: content)
            view.sizingOptions = []
            view.translatesAutoresizingMaskIntoConstraints = false
        }
    }

    private static let maximumDetachedHosts = 6

    private var hosts: OrderedDictionary<UUID, Mount> = [:]
    private(set) var preferredFocus: UUID?

    func requestFocus(_ id: UUID, alreadySelected: Bool = false) {
        preferredFocus = id
        switch alreadySelected ? hosts[id]?.slot : nil {
        case let slot?: slot.requestFocus { [weak self] in self?.resolveFocus(id) }
        case nil: break
        }
    }

    func resolveFocus(_ id: UUID) { preferredFocus = preferredFocus == id ? nil : preferredFocus }

    func retain(_ ids: Set<UUID>) {
        hosts.elements.forEach { id, mount in
            switch ids.contains(id) ? nil as Mount? : mount {
            case let retired?: retired.slot?.detach()
            case nil: break
            }
        }
        hosts.removeAll { id, _ in !ids.contains(id) }
        preferredFocus = preferredFocus.flatMap { ids.contains($0) ? $0 : nil }
    }

    func pruneDetached(keeping active: Set<UUID>) {
        let detached = hosts.elements.compactMap { id, mount in mount.slot == nil && !active.contains(id) ? id : nil }
        let overflow = max(0, detached.count - Self.maximumDetachedHosts)
        detached.prefix(overflow).forEach { id in hosts.removeValue(forKey: id) }
    }

    func host(for id: UUID, content: ScopedHostedContent<Subview>) -> Mount {
        switch hosts.index(forKey: id) {
        case let index?:
            let existing = hosts.values[index]
            hosts.moveSubrange(index...index, to: hosts.count)
            existing.view.rootView = content
            return existing
        case nil:
            let host = Mount(content: content)
            hosts[id] = host
            pruneDetached(keeping: [id])
            return host
        }
    }
}

@MainActor final class WorkbenchTabSlotView: NSView {
    private var host: WorkbenchTabMounts.Mount?
    private var inheritsFocus = false
    private var constraintsToHost: [NSLayoutConstraint] = []
    private var focusTask: Task<Void, Never>?
    private var onFocus: (@MainActor () -> Void)?

    isolated deinit { focusTask?.cancel() }

    fileprivate func mount(_ next: WorkbenchTabMounts.Mount, onFocus: (@MainActor () -> Void)?) {
        switch host === next ? nil : next {
        case let next?:
            let hadFocus = FocusTrap.containsResponder((unsafe window)?.firstResponder, inside: self)
            detach()
            next.slot?.detach()
            inheritsFocus = hadFocus
            let child = next.view
            addSubview(child)
            host = next
            next.slot = self
            constraintsToHost = [
                child.leadingAnchor.constraint(equalTo: leadingAnchor), child.trailingAnchor.constraint(equalTo: trailingAnchor), child.topAnchor.constraint(equalTo: topAnchor),
                child.bottomAnchor.constraint(equalTo: bottomAnchor)
            ]
            NSLayoutConstraint.activate(constraintsToHost)
        case nil: break
        }
        requestFocus(onFocus)
    }

    fileprivate func requestFocus(_ onFocus: (@MainActor () -> Void)?) {
        self.onFocus = onFocus
        scheduleFocus()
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
            host.slot = nil
        case nil: break
        }
        NSLayoutConstraint.deactivate(constraintsToHost)
        constraintsToHost = []
        host = nil
        inheritsFocus = false
        onFocus = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleFocus()
    }

    override func layout() {
        super.layout()
        scheduleFocus()
    }

    func focusContent(in window: NSWindow) -> Bool {
        switch host {
        case let host?:
            @MainActor func containsFocus() -> Bool { FocusTrap.containsResponder(window.firstResponder, inside: host.view) }
            @MainActor func restoreRemembered() -> Bool {
                switch host.responder {
                case let view? where (view === host.view || view.isDescendant(of: host.view)) && FocusRestoreStack.canRestore(view, in: window): window.makeFirstResponder(view) && containsFocus()
                default: false
                }
            }
            return containsFocus() || restoreRemembered() || (FocusTrap.focusInitialTarget(inside: host.view, in: window) && containsFocus())
        case nil: return false
        }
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SplitPlacement {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .leading: LocalizedStringResource("Split Leading", bundle: .module)
        case .trailing: LocalizedStringResource("Split Trailing", bundle: .module)
        case .top: LocalizedStringResource("Split Above", bundle: .module)
        case .bottom: LocalizedStringResource("Split Below", bundle: .module)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WorkbenchTabSlot: NSViewRepresentable {
    let id: UUID
    let content: Subview
    let mounts: WorkbenchTabMounts
    let activates: Bool

    func makeNSView(context _: Context) -> WorkbenchTabSlotView { WorkbenchTabSlotView() }

    func updateNSView(_ view: WorkbenchTabSlotView, context: Context) {
        let host = mounts.host(for: id, content: ScopedHostedContent(content: content, environment: context.environment))
        let wantsFocus = activates && mounts.preferredFocus == id
        let onFocus: @MainActor () -> Void = { [weak mounts] in mounts?.resolveFocus(id) }
        view.mount(host, onFocus: wantsFocus ? onFocus : nil)
    }

    static func dismantleNSView(_ view: WorkbenchTabSlotView, coordinator _: Void) { view.detach() }
}

public struct TabbedWorkbench<Pane: Hashable & Sendable, Document: Hashable & Sendable, Content: View>: View {
    private enum TabControlFocus: Hashable {
        case tab(UUID)
        case close(UUID)
    }

    private struct TabSplit {
        let tab: UUID
        let origin: Pane
        let anchor: UUID?
        let divider: UUID
    }

    // --- [CONFIGURATION]

    @Binding private var layout: WorkbenchTabLayout<Pane, Document>
    private let title: (Pane) -> LocalizedStringResource
    private let newPane: (@MainActor () -> Pane)?
    private let content: @MainActor (WorkbenchTab<Document>) -> Content
    private var permitsSplit: @MainActor (Pane, SplitPlacement) -> Bool = { _, _ in true }

    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @State private var window = WorkbenchWindow<Pane>()
    @State private var mounts = WorkbenchTabMounts()
    @State private var drag: (token: UUID, tab: UUID)?
    @State private var closing: Set<UUID> = []
    @State private var pinned: Set<UUID> = []
    @State private var tabSplits: [Pane: TabSplit] = [:]
    @FocusState private var focusedTabControl: TabControlFocus?

    public init(
        _ layout: Binding<WorkbenchTabLayout<Pane, Document>>, paneTitle: @escaping (Pane) -> LocalizedStringResource, newPane: (@MainActor () -> Pane)? = nil,
        @ContentBuilder content: @escaping @MainActor (WorkbenchTab<Document>) -> Content
    ) {
        _layout = layout
        title = paneTitle
        self.newPane = newPane
        self.content = content
    }

    public func allowsSplit(_ policy: @escaping @MainActor (Pane, SplitPlacement) -> Bool) -> Self {
        var workbench = self
        workbench.permitsSplit = policy
        return workbench
    }

    // --- [PRESENTATION]

    public var body: some View {
        let panes = layout.window.tree.leaves
        let tabs = layout.groups.values.flatMap(\.tabs)
        let visibleTabIDs = Set(layout.window.tree.visiblePanes.compactMap { pane in layout.groups[pane]?.selected?.id })
        let selected = layout.window.activePane.flatMap { layout.groups[$0]?.selected?.id }
        let declared = ForEach(tabs) { tab in content(tab).environment(\.commandScopeDepth, tab.id == selected ? commandScopeDepth.map { $0 + 2 } : nil).containerValue(\.workbenchTabID, tab.id) }
        return Group(subviews: declared) { children in
            let entries = Dictionary(children.compactMap { child in child.containerValues.workbenchTabID.map { ($0, child) } }, uniquingKeysWith: { first, _ in first })
            let pinned = Set(entries.compactMap { id, child in child.containerValues.workbenchPanel?.isPinned == true ? id : nil })
            let state = Binding(get: { layout.window }, set: { layout = layout.replacingWindow($0) })
            Workbench(state, panes: Array(OrderedSet(panes + layout.groups.keys))) { pane in groupView(pane, entries: entries) }.allowsSplit(permitsSplit).restoresLayout(restore).onChange(
                of: pinned, initial: true
            ) { _, current in self.pinned = current }
        }.observeWindow(onChange: { window.window = $0 }).onChange(of: Set(tabs.map(\.id)), initial: true) { _, ids in mounts.retain(ids) }.onChange(of: visibleTabIDs, initial: true) {
            _, visible in mounts.pruneDetached(keeping: visible)
        }.onChange(of: Set(layout.groups.keys)) { _, panes in
            tabSplits = tabSplits.filter { pane, _ in panes.contains(pane) }
        }
    }

    private func groupView(_ pane: Pane, entries: [UUID: Subview]) -> some View {
        let group = layout.groups[pane] ?? WorkbenchTabGroup()
        let active = layout.window.activePane == pane
        return VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: metrics.tabSpacing ?? theme.spacing.xxs) {
                        ForEach(group.tabs) { tab in
                            tabButton(tab, in: pane, panel: entries[tab.id]?.containerValues.workbenchPanel, isSelected: group.selected?.id == tab.id, isActivePane: active).id(tab.id)
                        }
                        tabDropTarget(Rectangle().fill(.clear).frame(width: metrics.trailingDropTargetWidth ?? theme.spacing.lg), in: pane, before: nil)
                    }.padding(.horizontal, metrics.tabBarHorizontalPadding ?? theme.spacing.xs).onRovingMoveCommand(axes: .horizontal) { delta in
                        let ids = group.tabs.map(\.id)
                        let current: UUID? =
                            switch focusedTabControl {
                            case .tab(let id), .close(let id): ids.contains(id) ? id : group.selected?.id
                            case nil: group.selected?.id
                            }
                        let next: UUID? =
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
                            select(target, in: pane)
                            return true
                        case nil: return false
                        }
                    }.onChange(of: group.tabs.map(\.id)) { previous, current in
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
            }.surface(.track(.bar), in: Rectangle())
            Group {
                switch group.selected.flatMap({ tab in entries[tab.id].map { (id: tab.id, view: $0) } }) {
                case let selected?: WorkbenchTabSlot(id: selected.id, content: selected.view, mounts: mounts, activates: active)
                case nil: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).modifier(
                WorkbenchZoneDrop(
                    validate: { token, zone in draggedTab(token).map { _ in zone.placement.map { newPane != nil && permitsSplit(pane, $0) } ?? true } ?? false },
                    perform: { token, zone in
                        switch draggedTab(token) {
                        case let tab?:
                            drag = nil
                            switch (zone.placement, newPane) {
                            case (nil, _): move(tab, to: .group(pane))
                            case (let placement?, let newPane?) where permitsSplit(pane, placement): move(tab, to: .split(newPane(), beside: pane, placement: placement))
                            default: break
                            }
                        case nil: break
                        }
                    }))
        }.panel(title(pane)).commands(LocalizedStringResource("Tabs", bundle: .module)) {
            commands(in: pane, group: group, panel: group.selected.flatMap { tab in entries[tab.id]?.containerValues.workbenchPanel })
        }
    }

    private func tabButton(_ tab: WorkbenchTab<Document>, in pane: Pane, panel: PanelDescriptor?, isSelected: Bool, isActivePane: Bool) -> some View {
        let name = panel?.title ?? "\(String(describing: tab.document))"
        let pinned = tab.kind == .pinned || panel?.isPinned == true
        let isTabActive = isSelected && isActivePane && appearsActive
        let tabShape = metrics.tabCornerRadius.map { radius in ConcentricRectangle(corners: .fixed(radius), isUniform: true) } ?? theme.surfaceShape(.control)
        let label = HStack(spacing: metrics.tabLabelSpacing ?? theme.spacing.xs) {
            panel?.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
            Text(name).italic(tab.kind == .preview).lineLimit(1)
            panel?.isDirty == true ? Image(systemName: "circle.fill").font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text("Unsaved Changes", bundle: .module)) : nil
        }.contentShape(.rect)
        let button = Button {
            select(tab.id, in: pane)
        } label: {
            label
        }.buttonStyle(.plain).focused($focusedTabControl, equals: .tab(tab.id)).focusEffectDisabled().focusVisibleRing(isFocused: focusedTabControl == .tab(tab.id), in: tabShape)
            .accessibilityAddTraits(isSelected ? .isSelected : []).draggable(SplitDropPayload.self) {
                let token = UUID()
                drag = (token, tab.id)
                return SplitDropPayload(id: token)
            }
        return tabDropTarget(
            HStack(spacing: metrics.tabContentSpacing ?? theme.spacing.sm) {
                button
                pinned ? Image(systemName: "pin.fill").accessibilityLabel(Text("Pinned", bundle: .module)) : nil
                pinned
                    ? nil
                    : Button {
                        Task { await close(tab.id, panel: panel) }
                    } label: {
                        Image(systemName: "xmark").accessibilityLabel(Text(WorkbenchStrings.closeNamed(String(localized: name))))
                    }.buttonStyle(.plain).focused($focusedTabControl, equals: .close(tab.id)).focusEffectDisabled()
                        .focusVisibleRing(isFocused: focusedTabControl == .close(tab.id), tier: .pill).disabled(closing.contains(tab.id))
            }.font(theme.typography.caption).foregroundStyle(isTabActive ? theme.colors.primary : theme.colors.secondary).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity).padding(
                .horizontal, metrics.tabHorizontalPadding ?? theme.spacing.sm
            ).padding(.vertical, metrics.tabVerticalPadding ?? theme.spacing.xs).background(
                isSelected ? theme.colors.selection.swiftUIColor.opacity(isActivePane && appearsActive ? 1 : theme.controls.inactiveOpacity) : .clear, in: tabShape), in: pane, before: tab.id
        ).contextMenu {
            Button(tab.kind == .pinned ? LocalizedStringResource("Unpin Tab", bundle: .module) : LocalizedStringResource("Pin Tab", bundle: .module)) {
                layout = layout.settingKind(tab.kind == .pinned ? .regular : .pinned, of: tab.id, in: pane)
            }
            switch tab.kind {
            case .preview: Button(LocalizedStringResource("Keep Tab", bundle: .module)) { layout = layout.settingKind(.regular, of: tab.id, in: pane) }
            case .regular, .pinned: EmptyView()
            }
            Menu(LocalizedStringResource("Move Tab", bundle: .module)) {
                ForEach(layout.window.tree.leaves.filter { $0 != pane }, id: \.self) { target in Button(title(target)) { move(tab.id, to: .group(target)) } }
                switch newPane {
                case let newPane?:
                    ForEach(SplitPlacement.allCases, id: \.self) { placement in
                        Button(placement.title) { move(tab.id, to: .split(newPane(), beside: pane, placement: placement)) }.disabled(!permitsSplit(pane, placement))
                    }
                case nil: EmptyView()
                }
            }.disabled(layout.window.tree.count < 2 && newPane == nil)
        }
    }

    private func tabDropTarget(_ target: some View, in pane: Pane, before anchor: UUID?) -> some View {
        target.dropDestination(for: SplitDropPayload.self) { payloads, _ in
            switch draggedTab(payloads.first?.id) {
            case let tab?:
                drag = nil
                move(tab, to: .group(pane, before: anchor))
            case nil: break
            }
        }.dropConfiguration { session in
            let token = session.localSession?.draggedItemIDs(for: UUID.self).first
            let accepted = draggedTab(token).map { $0 != anchor } == true
            return DropConfiguration(operation: accepted ? .move : .cancel)
        }
    }

    private func draggedTab(_ token: UUID?) -> UUID? { drag.flatMap { source in source.token == token && layout.owner(of: source.tab) != nil ? source.tab : nil } }

    // --- [TRANSITIONS]

    private func select(_ id: UUID, in pane: Pane) {
        switch layout.groups[pane]?[id] {
        case .some:
            let next = layout.selecting(id, in: pane)
            mounts.requestFocus(id, alreadySelected: next == layout)
            layout = next
        case nil: break
        }
    }

    private func move(_ id: UUID, to target: WorkbenchTabLayout<Pane, Document>.Destination) {
        let next = layout.moving(id, to: target, allowsSplit: permitsSplit)
        switch next == layout ? nil : next {
        case let updated?:
            switch (target, layout.owner(of: id)) {
            case (.split(let destination, _, _), let origin?):
                let anchor = layout.groups[origin]?.tabs.drop(while: { $0.id != id }).dropFirst().first?.id
                tabSplits[destination] = updated.window.tree.enclosingSplitID(of: destination).map { TabSplit(tab: id, origin: origin, anchor: anchor, divider: $0) }
            default: break
            }
            mounts.requestFocus(id)
            layout = updated
        case nil: break
        }
    }

    private func restore(_ direction: NavigationDirection, _ windowState: WorkbenchWindowState<Pane>) -> WorkbenchWindowState<Pane> {
        let prior = layout.window.tree
        let next = windowState.tree
        let (joined, divided) = direction == .back ? (next, prior) : (prior, next)
        let retained = Set(joined.leaves)
        let move = divided.leaves.lazy.filter { !retained.contains($0) }.compactMap { [tabSplits] pane -> (tab: UUID, from: Pane, to: Pane, anchor: UUID?)? in
            tabSplits[pane].flatMap { split in
                switch (direction, divided.enclosingSplitID(of: pane)) {
                case (.back, split.divider): (split.tab, pane, split.origin, split.anchor)
                case (.forward, split.divider): (split.tab, split.origin, pane, nil)
                default: nil
                }
            }
        }.first { move in next.contains(move.to) && layout.owner(of: move.tab) == move.from && layout.groups[move.to] != nil }
        switch move {
        case let move?:
            let anchor = move.anchor.flatMap { layout.groups[move.to]?[$0]?.id }
            let state = WorkbenchWindowState(next, activePane: next.visiblePanes.contains(move.to) ? move.to : windowState.activePane)
            let restored = layout.moving(move.tab, to: .group(move.to, before: anchor)).replacingWindow(state)
            mounts.requestFocus(move.tab)
            layout = restored
            return restored.window
        case nil: return windowState
        }
    }

    private func close(_ id: UUID, panel: PanelDescriptor?) async {
        switch (layout.owner(of: id).flatMap({ layout.groups[$0]?[id] }), closing.contains(id)) {
        case (let tab?, false) where tab.kind != .pinned:
            closing.insert(id)
            defer { closing.remove(id) }
            let permitted = await panel?.permitsClose { prompt in await window.confirmClose(prompt, overlays: overlays) } ?? true
            switch (permitted && !Task.isCancelled && !pinned.contains(id), layout.owner(of: id)) {
            case (true, let owner?):
                let next = layout.closing(id, in: owner)
                switch next.groups[owner]?.selected?.id {
                case let successor? where layout.window.activePane == owner && layout.groups[owner]?.selected?.id == id && successor != id: mounts.requestFocus(successor)
                default: break
                }
                layout = next
            default: break
            }
        default: break
        }
    }

    private func commands(in pane: Pane, group: WorkbenchTabGroup<Document>, panel: PanelDescriptor?) -> [Command] {
        [
            Command(
                "interface.workbench.tabs.close", LocalizedStringResource("Close Tab", bundle: .module), systemImage: "xmark",
                isEnabled: group.selected.map { tab in tab.kind != .pinned && panel?.isPinned != true && !closing.contains(tab.id) } ?? false
            ) {
                switch group.selected {
                case let tab?: await close(tab.id, panel: panel)
                case nil: break
                }
            }, Command("interface.workbench.tabs.back", LocalizedStringResource("Go Back in Tabs", bundle: .module), isEnabled: group.stepping(.back) != nil) { step(.back, in: pane) },
            Command("interface.workbench.tabs.forward", LocalizedStringResource("Go Forward in Tabs", bundle: .module), isEnabled: group.stepping(.forward) != nil) { step(.forward, in: pane) },
            Command("interface.workbench.tabs.previous", LocalizedStringResource("Previous Tab", bundle: .module), isEnabled: group.tabs.count > 1) {
                switch FocusTrap.nextTarget(in: group.tabs.map(\.id), current: group.selected?.id, backward: true) {
                case let id?: select(id, in: pane)
                case nil: break
                }
            },
            Command("interface.workbench.tabs.next", LocalizedStringResource("Next Tab", bundle: .module), isEnabled: group.tabs.count > 1) {
                switch FocusTrap.nextTarget(in: group.tabs.map(\.id), current: group.selected?.id, backward: false) {
                case let id?: select(id, in: pane)
                case nil: break
                }
            }
        ].map { $0.targeting(group.selected?.id) }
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
}
