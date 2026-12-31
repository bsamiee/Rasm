internal import AppKit
internal import ConcurrencyExtras
internal import Encoding
internal import Foundation
internal import Logging
internal import Observation
internal import OrderedCollections
public import SwiftUI
public import Tagged

// --- [VALUES] --------------------------------------------------------------------------

private let logger = Logger(label: "Interface.Workbench")

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class WorkbenchWindow<ID: Hashable & Sendable, Subject: Hashable> {
    struct Occurrence: Hashable, Sendable {
        let id: ID
        let opening: UUID
    }

    struct Closing {
        let overlays: OverlayController?
        var remainsOpen: @MainActor (ID) -> Bool = { _ in false }
        let commit: @MainActor (ID) -> Void
    }

    private struct Opened {
        let subject: Subject
        let occurrence: Occurrence
        let panel: WorkbenchPaneDescriptor?
    }

    private var requests: [Occurrence: Task<Bool, Never>] = [:]

    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored private var opened: [ID: Opened] = [:]
    @ObservationIgnored private lazy var alerts = OverlayController()
    @ObservationIgnored private var batch: Task<Void, Never>?

    isolated deinit { cancelRequests() }

    func attach(to window: NSWindow?) {
        self.window = window
        switch window {
        case .some: ()
        case nil: cancelRequests()
        }
    }

    private func cancelRequests() {
        batch?.cancel()
        requests.values.forEach { $0.cancel() }
    }

    // --- [PRESENTATIONS]

    func adopt(_ subjects: [ID: Subject], panels: [ID: WorkbenchPaneDescriptor]) {
        let previous = opened
        opened = subjects.mapKeyedValues { id, subject in
            let occurrence = previous[id].flatMap { $0.subject == subject ? $0.occurrence : nil } ?? Occurrence(id: id, opening: UUID())
            return Opened(subject: subject, occurrence: occurrence, panel: panels[id])
        }
        requests.lazy.filter { self.occurrence(of: $0.key.id) != $0.key }.forEach { $0.value.cancel() }
    }

    func occurrence(of id: ID) -> Occurrence? { opened[id]?.occurrence }
    func isClosing(_ id: ID) -> Bool {
        let pending = requests
        return occurrence(of: id).map { pending[$0] != nil } ?? false
    }

    private func panel(of occurrence: Occurrence) -> WorkbenchPaneDescriptor? {
        opened[occurrence.id].flatMap { entry in entry.occurrence == occurrence ? entry.panel ?? WorkbenchPaneDescriptor(describing: occurrence.id) : nil }
    }

    // --- [CLOSING]

    @discardableResult func requestClose(_ id: ID, _ closing: Closing) -> Task<Bool, Never>? {
        switch occurrence(of: id) {
        case let occurrence? where requests[occurrence] == nil && opened[id]?.panel?.isPinned != true && !Task.isCancelled:
            let task = Task { @MainActor [weak self] in
                let isPermitted = await self?.permitsClose(occurrence, asking: closing.overlays) == true
                return self?.settle(occurrence, isPermitted: isPermitted, closing) == true
            }
            requests[occurrence] = task
            return task
        case nil, .some: return nil
        }
    }

    @discardableResult func close(_ id: ID, _ closing: Closing) async -> Bool {
        let task = requestClose(id, closing)
        return await withTaskCancellationHandler {
            await task?.value ?? false
        } onCancel: {
            task?.cancel()
        }
    }

    func requestClose(_ ids: [ID], _ closing: Closing) {
        let targets = ids.compactMap(occurrence)
        batch =
            batch
            ?? Task { @MainActor [weak self] in
                await self?.close(targets, closing)
                self?.batch = nil
            }
    }

    private func settle(_ occurrence: Occurrence, isPermitted: Bool, _ closing: Closing) -> Bool {
        requests[occurrence] = nil
        switch opened[occurrence.id] {
        case let entry? where isPermitted && !Task.isCancelled && entry.occurrence == occurrence && entry.panel?.isPinned != true:
            opened[occurrence.id] = nil
            closing.commit(occurrence.id)
            let refused = opened[occurrence.id] == nil && closing.remainsOpen(occurrence.id)
            opened[occurrence.id] = refused ? entry : opened[occurrence.id]
            return !refused
        case .some, nil: return false
        }
    }

    func close(_ targets: [Occurrence], _ closing: Closing) async {
        var remaining = targets.makeIterator()
        var target = remaining.next()
        while let current = target, !Task.isCancelled, await closes(current, closing) { target = remaining.next() }
    }

    private func closes(_ occurrence: Occurrence, _ closing: Closing) async -> Bool {
        switch panel(of: occurrence) {
        case let panel? where !panel.isPinned:
            let accepted = await close(occurrence.id, closing)
            return accepted || self.panel(of: occurrence)?.isPinned != false
        case .some, nil: return true
        }
    }

    private func permitsClose(_ occurrence: Occurrence, asking overlays: OverlayController?) async -> Bool {
        let overlays = overlays ?? window.map { _ in alerts }
        return await WorkbenchPaneDescriptor.permitsClose(
            { self.panel(of: occurrence) },
            ask: { question in
                switch overlays {
                case let overlays?: return await overlays.ask(question.title, message: question.message, answers: question.answers, on: window)
                case nil:
                    logger.warning("A pane stays open, as neither its window nor an overlay controller is there to ask with", metadata: ["pane": "\(String(localized: question.title))"])
                    return nil
                }
            },
            report: { error in
                _ = await overlays?.ask(
                    LocalizedStringResource("“\(String(localized: panel(of: occurrence)?.title ?? ""))” could not be saved.", bundle: .module), message: "\(error.localizedDescription)",
                    answers: [Overlay.Answer(LocalizedStringResource("OK", bundle: .module), value: ())], on: window)
            })
    }
}

@MainActor private final class VisibilityCommands<Pane: Hashable & Sendable> {
    private var derived: (panes: Set<Pane>, ids: [Pane: Command.ID])?

    func ids(for panes: [Pane], deriving id: (Pane) -> Command.ID?) -> [Pane: Command.ID] {
        let declared = Set(panes)
        let kept = derived.flatMap { $0.panes == declared ? $0.ids : nil }
        let ids = kept ?? Self.unique(panes.compactMap { pane in id(pane).map { (pane: pane, id: $0) } })
        derived = (declared, ids)
        return ids
    }

    private static func unique(_ stated: [(pane: Pane, id: Command.ID)]) -> [Pane: Command.ID] {
        let shared = Dictionary(grouping: stated, by: \.id).filter { $0.value.count > 1 }
        shared.keys.forEach { id in logger.warning("Several panes state one command identity, so none of them gets the command", metadata: ["id": "\(id.rawValue)"]) }
        return Dictionary(uniqueKeysWithValues: stated.filter { shared[$0.id] == nil }.map { ($0.pane, $0.id) })
    }
}

struct WorkbenchTabHosting {
    let undo: (@MainActor () -> Void)?
    let redo: (@MainActor () -> Void)?
    let update: @MainActor () -> Void
}

public struct Workbench<Pane: Hashable & Sendable, Content: View>: View {
    private struct PaneView: View {
        let owner: Workbench
        let pane: Pane
        let entries: OrderedDictionary<Pane, Subview>
        let tree: SplitTree<Pane>
        let isActive: Bool
        let isDragging: Bool

        @Environment(\.appearsActive) private var appearsActive
        @Environment(\.theme) private var theme
        @Environment(\.workbenchMetrics.header) private var metrics
        @FocusState private var isHeaderFocused: Bool

        var body: some View {
            let content = entries[pane]
            VStack(spacing: 0) {
                (content?.containerValues.workbenchPane).map(header)
                Group {
                    switch content {
                    case let content?: content
                    case nil: ProgressView(LocalizedStringResource.loading)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.focusable(interactions: .activate).focusSection().onMoveCommand { direction in owner.activate(owner.hosts.neighbor?(pane, direction)) }.modifier(
                WorkbenchZoneDrop<Pane>(
                    isEnabled: isDragging, validate: { id, edge in owner.dragSource.map { source in source.id == id && owner.canMove(source.pane, onto: pane, edge: edge) } ?? false },
                    perform: { id, edge in
                        switch owner.dragSource {
                        case let source? where source.id == id:
                            owner.dragSource = nil
                            owner.move(source.pane, onto: pane, edge: edge)
                        default: ()
                        }
                    }))
        }

        private func header(_ panel: WorkbenchPaneDescriptor) -> some View {
            let closing = owner.window.isClosing(pane)
            let close: @MainActor () -> Void = { owner.window.requestClose(pane, owner.closing) }
            let edges: [Edge?] = Edge.sides.map(Optional.some) + [nil]
            return HStack(spacing: metrics.itemSpacing?.nonnegativeFinite ?? theme.spacing.sm) {
                Button {
                    owner.hosts.requestFocus?(pane)
                    owner.activate(pane)
                } label: {
                    WorkbenchPaneLabel(panel: panel, spacing: metrics.labelSpacing).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }.buttonStyle(.plain).focused($isHeaderFocused).focusEffectDisabled().focusVisibleRing(isFocused: isHeaderFocused).draggable(SplitDropPayload<Pane>.self) {
                    let id = SplitDropPayload<Pane>.ID()
                    owner.dragSource = (id, pane)
                    return SplitDropPayload(id: id)
                }.dragConfiguration(.movesWithinApp).onDragSessionUpdated { session in
                    owner.drag.follow(session)
                    owner.dragSource = owner.drag.isUnderway ? owner.dragSource : nil
                }
                panel.isPinned ? Image(systemName: "pin.fill").accessibilityLabel(Text(.pinned)) : nil
                panel.isPinned ? nil : Button(panel.closeTitle, systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.borderless).help(Text(panel.closeTitle)).disabled(closing)
            }.font(theme.typography.caption).padding(.horizontal, metrics.horizontalPadding?.nonnegativeFinite ?? theme.spacing.sm).padding(
                .vertical, metrics.verticalPadding?.nonnegativeFinite ?? theme.spacing.xs
            ).surface(.material(metrics.material), in: Rectangle()).foregroundStyle(isActive && appearsActive ? theme.colors.primary : theme.colors.secondary).opacity(
                appearsActive ? 1 : theme.controls.inactiveOpacity
            ).contextMenu {
                panel.isPinned ? nil : Button(panel.closeTitle, action: close).disabled(closing)
                tree.count < 2
                    ? nil
                    : Menu(LocalizedStringResource.movePanel) {
                        ForEach(tree.leaves.filter { $0 != pane }, id: \.self) { target in
                            Menu(entries[target]?.containerValues.workbenchPane?.title ?? "\(String(describing: target))") {
                                ForEach(edges.filter { owner.canMove(pane, onto: target, edge: $0) }, id: \.self) { edge in
                                    Button(edge?.titles.place ?? LocalizedStringResource.swap) { owner.move(pane, onto: target, edge: edge) }
                                }
                            }
                        }
                    }
            }
        }
    }

    private struct Admission: Equatable {
        let panes: Set<Pane>
        let collapsible: Set<Pane>

        func apply(_ tree: SplitTree<Pane>) -> SplitTree<Pane> { tree.retaining(panes.contains, allowingCollapse: collapsible.contains) }
    }

    @Binding private var layout: WorkbenchLayout<Pane>

    private let panes: [Pane]
    private let content: @MainActor (Pane) -> Content
    private var canSplit: @MainActor (Pane, Edge) -> Bool = { _, _ in true }
    private var standard: (tree: SplitTree<Pane>, visibilityID: (Pane) -> Command.ID?)?
    private var hosting: WorkbenchTabHosting?

    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics

    @State private var history: History<SplitTree<Pane>>
    @State private var dragSource: (id: SplitDropPayload<Pane>.ID, pane: Pane)?
    @State private var drag = SplitDrag()
    @State private var window = WorkbenchWindow<Pane, Pane>()
    @State private var hosts = WorkbenchHosts<Pane>()
    @State private var visibility = VisibilityCommands<Pane>()

    public init(_ layout: Binding<WorkbenchLayout<Pane>>, panes: some Sequence<Pane>, historyDepth: Int = 64, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.panes = Array(OrderedSet(panes))
        self.content = content
        _layout = layout
        _history = State(initialValue: History(layout.wrappedValue.tree, limit: historyDepth))
    }

    public func standardLayout(_ tree: SplitTree<Pane>) -> Self where Pane: Codable {
        standardLayout(tree) { (pane: Pane) -> Command.ID? in
            switch Result(catching: { try JSONEncoder(outputFormatting: .sortedKeys).encode([pane]) }) {
            case .success(let identity): return Command.ID(rawValue: "interface.workbench.visibility.\(identity.base64EncodedString())")
            case .failure(let error):
                logger.warning("Failed to encode the identity of a pane, so it gets no visibility command", metadata: ["error": "\(error)"])
                return nil
            }
        }
    }

    public func standardLayout(_ tree: SplitTree<Pane>, visibilityID: @escaping (Pane) -> Command.ID?) -> Self {
        var workbench = self
        workbench.standard = (tree, visibilityID)
        return workbench
    }

    public func allowsSplit(_ policy: @escaping @MainActor (Pane, Edge) -> Bool) -> Self {
        var workbench = self
        workbench.canSplit = policy
        return workbench
    }

    func hosting(_ tabs: WorkbenchTabHosting) -> Self {
        var workbench = self
        workbench.hosting = tabs
        return workbench
    }

    // --- [PRESENTATION]

    public var body: some View {
        let active = layout.activePane
        let declared = ForEach(panes, id: \.self) { pane in
            content(pane).environment(\.commandScopeDepth, pane == active ? commandScopeDepth.map { $0 + 1 } : nil).containerValue(\.workbenchPaneID, ConcurrencyExtras.AnyHashableSendable(pane))
        }
        return Group(subviews: declared) { children in mounted(children) }.observeWindow(onChange: { window.attach(to: $0) })
    }

    private func mounted(_ children: SubviewsCollection) -> some View {
        let identified = children.compactMap { child -> (Pane, Subview)? in (child.containerValues.workbenchPaneID?.base as? Pane).map { id in (id, child) } }
        let entries = OrderedDictionary(identified, uniquingKeysWith: { first, _ in first })
        let panels = Dictionary(uniqueKeysWithValues: entries.compactMap { id, child in child.containerValues.workbenchPane.map { (id, $0) } })
        let sizes = panels.compactMapValues(\.size)
        let admission = Admission(panes: Set(panes), collapsible: Set(sizes.compactMap { id, size in size.isCollapsible ? id : nil }))
        let desired = layout
        let shown = desired.replacingTree(admission.apply(desired.tree))
        let (tree, active) = (shown.tree, shown.activePane)
        let host = WorkbenchRepresentable(
            tree: tree, activePane: active, sizes: sizes, hostsTabs: hosting != nil, hosts: hosts,
            onUpdate: { [window, hosting] in
                window.adopt(Dictionary(uniqueKeysWithValues: tree.leaves.map { ($0, $0) }), panels: panels)
                hosting?.update()
            }, onTreeChanged: { next in commit(next) }, onFocusChanged: { pane in activate(pane) },
            content: { [isDragging = dragSource != nil] pane in PaneView(owner: self, pane: pane, entries: entries, tree: tree, isActive: active == pane, isDragging: isDragging) })
        let commandTarget = active.flatMap { entries[$0] == nil ? nil : $0 }
        return host.commands(LocalizedStringResource.panels, placement: .after(.sidebar)) { commands(tree: tree, active: commandTarget, entries: entries, admission: admission) }.onChange(
            of: admission
        ) { _, admission in history = history.mapping(admission.apply) }.onChange(of: [desired, shown], initial: true) {
            switch hosting {
            case .some: ()
            case nil: history.commit(shown.tree)
            }
            $layout.commit(shown)
        }
    }

    private func commands(tree: SplitTree<Pane>, active activePane: Pane?, entries: OrderedDictionary<Pane, Subview>, admission: Admission) -> [Command] {
        let panel = activePane.flatMap { entries[$0]?.containerValues.workbenchPane }
        let canClose = activePane.map { panel?.isPinned != true && !window.isClosing($0) } ?? false
        let zoom: (title: LocalizedStringResource, systemImage: String, pane: Pane?) =
            tree.zoomedPane == nil
            ? (LocalizedStringResource.zoomPanel, "arrow.up.left.and.arrow.down.right", activePane) : (LocalizedStringResource.restorePanelLayout, "arrow.down.right.and.arrow.up.left", nil)
        let (left, right): (MoveCommandDirection, MoveCommandDirection) = layoutDirection == .rightToLeft ? (.right, .left) : (.left, .right)
        let extensions: [(id: Command.ID, title: LocalizedStringResource, key: KeyEquivalent, direction: MoveCommandDirection)] = [
            ("interface.workbench.extend-left", LocalizedStringResource.extendPanelLeft, .leftArrow, left),
            ("interface.workbench.extend-right", LocalizedStringResource.extendPanelRight, .rightArrow, right), ("interface.workbench.extend-up", LocalizedStringResource.extendPanelUp, .upArrow, .up),
            ("interface.workbench.extend-down", LocalizedStringResource.extendPanelDown, .downArrow, .down)
        ]
        let extended = { @MainActor (tree: SplitTree<Pane>, direction: MoveCommandDirection) in
            activePane.map { tree.resizing($0, toward: direction, by: metrics.divider.step, in: SplitTree<Pane>.unitBounds) } ?? tree
        }
        let extendCommands = extensions.map { id, title, key, direction in
            Command(id, title, shortcuts: [.key(key, modifiers: [.control, .command])], isEnabled: extended(tree, direction) != tree, recordsRecent: false) {
                animated { commit(extended(layout.tree, direction)) }
            }.targeting(activePane)
        }
        let undoing: (@MainActor () -> Void)? = history.canUndo ? { @MainActor in restore { $0.undo() } } : nil
        let redoing: (@MainActor () -> Void)? = history.canRedo ? { @MainActor in restore { $0.redo() } } : nil
        let (undo, redo) = hosting.map { ($0.undo, $0.redo) } ?? (undoing, redoing)
        let hasNeighbors = tree.visiblePanes.count > 1
        let layoutCommands: [Command] =
            [
                Command("interface.workbench.close", LocalizedStringResource.closePanel, systemImage: "xmark", isEnabled: canClose) { await close(activePane) }.targeting(activePane),
                Command("interface.workbench.zoom", zoom.title, systemImage: zoom.systemImage, isEnabled: activePane != nil && tree.count > 1) { commit(layout.tree.settingZoom(zoom.pane)) }.targeting(
                    activePane),
                Command("interface.workbench.equalize", LocalizedStringResource.equalizePanels, systemImage: "rectangle.split.2x1", isEnabled: tree != tree.equalized()) {
                    animated { commit(layout.tree.equalized()) }
                }, Command("interface.workbench.undo-layout", LocalizedStringResource.undoLayoutChange, systemImage: "arrow.uturn.backward", isEnabled: undo != nil) { undo?() },
                Command("interface.workbench.redo-layout", LocalizedStringResource.redoLayoutChange, systemImage: "arrow.uturn.forward", isEnabled: redo != nil) { redo?() },
                Command("interface.workbench.previous", LocalizedStringResource.previousPanel, isEnabled: hasNeighbors) { activate(layout.tree.orderedNeighbor(of: activePane, direction: .back)) }
                    .targeting(activePane),
                Command("interface.workbench.next", LocalizedStringResource.nextPanel, isEnabled: hasNeighbors) { activate(layout.tree.orderedNeighbor(of: activePane, direction: .forward)) }
                    .targeting(activePane)
            ] + extendCommands
        switch standard {
        case (let stated, let visibilityID)?:
            let standard = admission.apply(stated)
            let ids = visibility.ids(for: panes, deriving: visibilityID)
            let canInsert = tree.isEmpty || tree.insertion(beside: activePane, allows: canSplit) != nil
            let visible = Set(tree.settingZoom(nil).visiblePanes)
            let members = Set(tree.leaves)
            let reset = Command("interface.workbench.reset-layout", LocalizedStringResource.resetPanelLayout, systemImage: "arrow.counterclockwise", isEnabled: tree != standard) { commit(standard) }
            return layoutCommands + [reset]
                + entries.compactMap { pane, child in
                    let panel = child.containerValues.workbenchPane
                    let title = String(localized: panel?.title ?? "\(String(describing: pane))")
                    let hides = visible.contains(pane)
                    let isClosable = panel?.isPinned != true && !window.isClosing(pane)
                    let isInsertable = members.contains(pane) || canInsert
                    let (label, enabled): (LocalizedStringResource, Bool) =
                        hides ? (LocalizedStringResource("Hide \(title)", bundle: .module), isClosable) : (LocalizedStringResource("Show \(title)", bundle: .module), isInsertable)
                    return ids[pane].map { id in Command(id, label, systemImage: panel?.systemImage, isEnabled: enabled) { await hides ? close(pane) : reveal(pane) }.targeting(hides) }
                }
        case nil: return layoutCommands
        }
    }

    // --- [LAYOUT]

    private var closing: WorkbenchWindow<Pane, Pane>.Closing { .init(overlays: overlays, remainsOpen: { layout.tree.contains($0) }, commit: { pane in commit(layout.tree.removing(pane)) }) }

    private func commit(_ tree: SplitTree<Pane>, activating pane: Pane? = nil) { $layout.commit(layout.replacingTree(tree.retaining(Set(panes).contains), activating: pane)) }
    private func activate(_ pane: Pane?) { $layout.commit(layout.replacingTree(layout.tree, activating: pane)) }
    private func reveal(_ pane: Pane) { commit(layout.tree.revealing(pane, beside: layout.activePane, allows: canSplit), activating: pane) }
    private func animated(_ change: () -> Void) { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy), change) }

    private func restore(_ step: (inout History<SplitTree<Pane>>) -> Bool) {
        let restored = step(&history) ? history.current : layout.tree
        animated { commit(restored) }
    }

    private func canMove(_ pane: Pane, onto target: Pane, edge: Edge?) -> Bool {
        pane != target && layout.tree.contains(pane) && layout.tree.contains(target) && (edge.map { canSplit(target, $0) } ?? true)
    }

    private func move(_ pane: Pane, onto target: Pane, edge: Edge?) {
        let current = layout.tree
        let next: SplitTree<Pane>? =
            switch (canMove(pane, onto: target, edge: edge), edge) {
            case (true, let placement?): current.removing(pane).inserting(pane, relativeTo: target, placement: placement)
            case (true, nil): current.swapping(pane, with: target)
            case (false, _): nil
            }
        switch next {
        case let tree?: commit(tree.revealing(pane), activating: pane)
        case nil: ()
        }
    }

    private func close(_ pane: Pane?) async {
        switch pane {
        case let pane?: await window.close(pane, closing)
        case nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchPaneID: ConcurrencyExtras.AnyHashableSendable? }
