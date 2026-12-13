public import AppKit
internal import CoreTransferable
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

    private var hosts: [UUID: Mount] = [:]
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
        hosts = hosts.filter { id, _ in ids.contains(id) }
        preferredFocus = preferredFocus.flatMap { ids.contains($0) ? $0 : nil }
    }

    func host(for id: UUID, content: ScopedHostedContent<Subview>) -> Mount {
        switch hosts[id] {
        case let existing?:
            existing.view.rootView = content
            return existing
        case nil:
            let host = Mount(content: content)
            hosts[id] = host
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
        switch host {
        case let current? where current === next: break
        default:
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
        }
        requestFocus(onFocus)
    }

    fileprivate func requestFocus(_ onFocus: (@MainActor () -> Void)?) {
        self.onFocus = onFocus
        scheduleFocus()
    }

    fileprivate func detach() {
        host.map { host in
            FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder).flatMap { view in view === host.view || view.isDescendant(of: host.view) ? view : nil }.map { host.responder = $0 }
            host.view.removeFromSuperview()
            host.slot = nil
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
        host.map { host in
            @MainActor func containsFocus() -> Bool { FocusTrap.containsResponder(window.firstResponder, inside: host.view) }
            return containsFocus()
                || host.responder.map { view in
                    (view === host.view || view.isDescendant(of: host.view)) && FocusRestoreStack.canRestore(view, in: window) && window.makeFirstResponder(view) && containsFocus()
                } == true || (FocusTrap.focusInitialTarget(inside: host.view, in: window) && containsFocus())
        } ?? false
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
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.theme) private var theme
    @State private var window = WorkbenchWindow<Pane>()
    @State private var mounts = WorkbenchTabMounts()
    @State private var drag: (token: UUID, tab: UUID)?
    @State private var closing: Set<UUID> = []
    @State private var pinned: Set<UUID> = []
    @State private var tabSplits: [Pane: TabSplit] = [:]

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
        let selected = layout.window.activePane.flatMap { layout.groups[$0]?.selected?.id }
        let declared = ForEach(tabs) { tab in content(tab).environment(\.commandScopeDepth, tab.id == selected ? commandScopeDepth.map { $0 + 2 } : nil).containerValue(\.workbenchTabID, tab.id) }
        return Group(subviews: declared) { children in
            let entries = Dictionary(children.compactMap { child in child.containerValues.workbenchTabID.map { ($0, child) } }, uniquingKeysWith: { first, _ in first })
            let pinned = Set(entries.compactMap { id, child in child.containerValues.workbenchPanel?.isPinned == true ? id : nil })
            let state = Binding(get: { layout.window }, set: { layout = layout.replacingWindow($0) })
            Workbench(state, panes: Array(OrderedSet(panes + layout.groups.keys))) { pane in groupView(pane, entries: entries) }.allowsSplit(permitsSplit).restoresLayout(restore).onChange(
                of: pinned, initial: true
            ) { _, current in self.pinned = current }
        }.observeWindow { window.window = $0 }.onChange(of: Set(tabs.map(\.id)), initial: true) { _, ids in mounts.retain(ids) }.onChange(of: Set(layout.groups.keys)) { _, panes in
            tabSplits = tabSplits.filter { pane, _ in panes.contains(pane) }
        }
    }

    private func groupView(_ pane: Pane, entries: [UUID: Subview]) -> some View {
        let group = layout.groups[pane] ?? WorkbenchTabGroup()
        let active = layout.window.activePane == pane
        return VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 1) {
                        ForEach(group.tabs) { tab in tabButton(tab, in: pane, panel: entries[tab.id]?.containerValues.workbenchPanel, isSelected: group.selected?.id == tab.id).id(tab.id) }
                        tabDropTarget(Rectangle().fill(.clear).frame(width: 16), in: pane, before: nil)
                    }.padding(.horizontal, 4)
                }.scrollIndicators(.hidden).onChange(of: group.selected?.id, initial: true) { _, selected in selected.map { proxy.scrollTo($0) } }
            }.background(.bar)
            Group {
                switch group.selected.flatMap({ tab in entries[tab.id].map { (tab.id, $0) } }) {
                case let (id, view)?: WorkbenchTabSlot(id: id, content: view, mounts: mounts, activates: active)
                case nil: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).modifier(
                WorkbenchZoneDrop(
                    validate: { token, zone in draggedTab(token).map { _ in zone.placement.map { newPane != nil && permitsSplit(pane, $0) } ?? true } ?? false },
                    perform: { token, zone in
                        draggedTab(token).map { tab in
                            drag = nil
                            let destination: WorkbenchTabLayout<Pane, Document>.Destination? =
                                switch (zone.placement, newPane) {
                                case (nil, _): .group(pane)
                                case (let placement?, let newPane?) where permitsSplit(pane, placement): .split(newPane(), beside: pane, placement: placement)
                                default: nil
                                }
                            destination.map { move(tab, to: $0) }
                        }
                    }))
        }.panel(title(pane)).commands(LocalizedStringResource("Tabs", bundle: .module)) {
            commands(in: pane, group: group, panel: group.selected.flatMap { tab in entries[tab.id]?.containerValues.workbenchPanel })
        }
    }

    private func tabButton(_ tab: WorkbenchTab<Document>, in pane: Pane, panel: PanelDescriptor?, isSelected: Bool) -> some View {
        let name = panel?.title ?? "\(String(describing: tab.document))"
        let pinned = tab.kind == .pinned || panel?.isPinned == true
        let label = HStack(spacing: 4) {
            panel?.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
            Text(name).italic(tab.kind == .preview).lineLimit(1)
            panel?.isDirty == true ? Image(systemName: "circle.fill").font(.system(size: 6)).accessibilityLabel(Text("Unsaved Changes", bundle: .module)) : nil
        }.contentShape(.rect)
        let button = Button {
            select(tab.id, in: pane)
        } label: {
            label
        }.buttonStyle(.plain).accessibilityAddTraits(isSelected ? .isSelected : []).draggable(SplitDropPayload.self) {
            let token = UUID()
            drag = (token, tab.id)
            return SplitDropPayload(id: token)
        }
        return tabDropTarget(
            HStack(spacing: 6) {
                button
                pinned ? Image(systemName: "pin.fill").accessibilityLabel(Text("Pinned", bundle: .module)) : nil
                pinned
                    ? nil
                    : Button {
                        Task { await close(tab.id, panel: panel) }
                    } label: {
                        Image(systemName: "xmark").accessibilityLabel(Text(WorkbenchStrings.closeNamed(String(localized: name))))
                    }.buttonStyle(.plain).disabled(closing.contains(tab.id))
            }.font(.caption).padding(.horizontal, 7).padding(.vertical, 5).background(isSelected ? theme.colors.selection.swiftUIColor : .clear, in: .rect(cornerRadius: 4)), in: pane, before: tab.id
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
            draggedTab(payloads.first?.id).map { tab in
                drag = nil
                move(tab, to: .group(pane, before: anchor))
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
        layout.groups[pane]?[id].map { _ in
            let next = layout.selecting(id, in: pane)
            mounts.requestFocus(id, alreadySelected: next == layout)
            layout = next
        }
    }

    private func move(_ id: UUID, to target: WorkbenchTabLayout<Pane, Document>.Destination) {
        let next = layout.moving(id, to: target, allowsSplit: permitsSplit)
        switch layout {
        case next: break
        default:
            switch (target, layout.owner(of: id)) {
            case (.split(let destination, _, _), let origin?):
                let anchor = layout.groups[origin]?.tabs.drop(while: { $0.id != id }).dropFirst().first?.id
                tabSplits[destination] = next.window.tree.enclosingSplitID(of: destination).map { TabSplit(tab: id, origin: origin, anchor: anchor, divider: $0) }
            default: break
            }
            mounts.requestFocus(id)
            layout = next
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
        return move.map { move in
            let anchor = move.anchor.flatMap { layout.groups[move.to]?[$0]?.id }
            let state = WorkbenchWindowState(next, activePane: next.visiblePanes.contains(move.to) ? move.to : windowState.activePane)
            let restored = layout.moving(move.tab, to: .group(move.to, before: anchor)).replacingWindow(state)
            mounts.requestFocus(move.tab)
            layout = restored
            return restored.window
        } ?? windowState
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
                FocusTrap.nextTarget(in: group.tabs.map(\.id), current: group.selected?.id, backward: true).map { select($0, in: pane) }
            },
            Command("interface.workbench.tabs.next", LocalizedStringResource("Next Tab", bundle: .module), isEnabled: group.tabs.count > 1) {
                FocusTrap.nextTarget(in: group.tabs.map(\.id), current: group.selected?.id, backward: false).map { select($0, in: pane) }
            }
        ].map { $0.targeting(group.selected?.id) }
    }

    private func step(_ direction: NavigationDirection, in pane: Pane) {
        layout.stepping(direction, in: pane).map { next in
            next.groups[pane]?.selected.map { tab in mounts.requestFocus(tab.id) }
            layout = next
        }
    }
}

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
