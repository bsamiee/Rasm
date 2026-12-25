public import AppKit
internal import ConcurrencyExtras
internal import Encoding
public import Foundation
internal import Logging
internal import OrderedCollections
public import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let workbenchLogger = Logger(label: "Interface.Workbench")

// --- [TYPES] ---------------------------------------------------------------------------

public struct WorkbenchMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var headerHorizontalPadding: CGFloat?
    public var headerVerticalPadding: CGFloat?
    public var headerItemSpacing: CGFloat?
    public var headerLabelSpacing: CGFloat?
    public var tabBarHorizontalPadding: CGFloat?
    public var tabSpacing: CGFloat?
    public var tabHorizontalPadding: CGFloat?
    public var tabVerticalPadding: CGFloat?
    public var tabContentSpacing: CGFloat?
    public var tabLabelSpacing: CGFloat?
    public var tabCornerRadius: CGFloat?
    public var trailingDropTargetWidth: CGFloat?
    public var dropZoneEdgeFraction: CGFloat
    public var dropPreviewOpacity: Double?
    public var dividerHitHalo: CGFloat
    public var dividerAccessibilityStep: CGFloat
    public var splitResizeDuration: TimeInterval?

    public init(
        headerHorizontalPadding: CGFloat? = nil, headerVerticalPadding: CGFloat? = nil, headerItemSpacing: CGFloat? = nil, headerLabelSpacing: CGFloat? = nil, tabBarHorizontalPadding: CGFloat? = nil,
        tabSpacing: CGFloat? = nil, tabHorizontalPadding: CGFloat? = nil, tabVerticalPadding: CGFloat? = nil, tabContentSpacing: CGFloat? = nil, tabLabelSpacing: CGFloat? = nil,
        tabCornerRadius: CGFloat? = nil, trailingDropTargetWidth: CGFloat? = nil, dropZoneEdgeFraction: CGFloat = 0.25, dropPreviewOpacity: Double? = nil, dividerHitHalo: CGFloat = 3,
        dividerAccessibilityStep: CGFloat = 0.05, splitResizeDuration: TimeInterval? = nil
    ) {
        self.headerHorizontalPadding = headerHorizontalPadding.flatMap(\.nonnegativeFinite)
        self.headerVerticalPadding = headerVerticalPadding.flatMap(\.nonnegativeFinite)
        self.headerItemSpacing = headerItemSpacing.flatMap(\.nonnegativeFinite)
        self.headerLabelSpacing = headerLabelSpacing.flatMap(\.nonnegativeFinite)
        self.tabBarHorizontalPadding = tabBarHorizontalPadding.flatMap(\.nonnegativeFinite)
        self.tabSpacing = tabSpacing.flatMap(\.nonnegativeFinite)
        self.tabHorizontalPadding = tabHorizontalPadding.flatMap(\.nonnegativeFinite)
        self.tabVerticalPadding = tabVerticalPadding.flatMap(\.nonnegativeFinite)
        self.tabContentSpacing = tabContentSpacing.flatMap(\.nonnegativeFinite)
        self.tabLabelSpacing = tabLabelSpacing.flatMap(\.nonnegativeFinite)
        self.tabCornerRadius = tabCornerRadius.flatMap(\.nonnegativeFinite)
        self.trailingDropTargetWidth = trailingDropTargetWidth.flatMap(\.nonnegativeFinite)
        self.dropZoneEdgeFraction = SplitDropZone.clampedEdgeFraction(dropZoneEdgeFraction)
        self.dropPreviewOpacity = dropPreviewOpacity.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.dividerHitHalo = dividerHitHalo.nonnegativeFinite ?? 3
        self.dividerAccessibilityStep = dividerAccessibilityStep.isFinite ? min(max(dividerAccessibilityStep, 0.01), 0.5) : 0.05
        self.splitResizeDuration = splitResizeDuration.flatMap(\.nonnegativeFinite)
    }

}

@MainActor final class WorkbenchWindow<Pane: Hashable> {
    weak var window: NSWindow?
    var neighbor: ((Pane, MoveCommandDirection) -> Pane?)?
    var requestFocus: ((Pane) -> Void)?
    var panels: [Pane: PanelDescriptor] = [:]

    func permitsClose(_ pane: Pane, overlays: OverlayController?) async -> Bool {
        let panel = panels[pane]
        let overlays = overlays ?? window.map { _ in OverlayController() }
        let isPermitted =
            await panel?.permitsClose { question in
                switch overlays {
                case let overlays?: return await overlays.ask(question.title, message: question.message, answers: question.answers, on: window)
                case nil:
                    workbenchLogger.warning("A panel stays open, as neither its window nor an overlay controller is there to ask with", metadata: ["panel": "\(String(localized: question.title))"])
                    return nil
                }
            } report: { error in
                _ = await overlays?.ask(
                    LocalizedStringResource("“\(String(localized: panel?.title ?? ""))” could not be saved.", bundle: .module), message: "\(error.localizedDescription)",
                    answers: [Overlay.Answer(LocalizedStringResource("OK", bundle: .module), value: ())], on: window)
            } ?? true
        return isPermitted && !Task.isCancelled && panels[pane]?.isPinned != true
    }
}

public struct Workbench<Pane: Hashable & Sendable, Content: View>: View {
    private enum LayoutSource {
        case tree(Binding<SplitTree<Pane>>)
        case state(Binding<WorkbenchWindowState<Pane>>)
        case managed(SplitTree<Pane>, persistence: (decode: (Data) -> WorkbenchWindowState<Pane>?, encode: (WorkbenchWindowState<Pane>) -> Data?)?, visibilityID: (Pane) -> CommandID?)
    }

    private struct LayoutAdmission: Equatable {
        let panes: Set<Pane>
        let collapsible: Set<Pane>
        let desired: WorkbenchWindowState<Pane>

        func apply(_ tree: SplitTree<Pane>) -> SplitTree<Pane> { tree.retaining(panes.contains, allowingCollapse: collapsible.contains) }
    }

    private let source: LayoutSource
    private let panes: [Pane]
    private let content: @MainActor (Pane) -> Content
    private var canSplit: @MainActor (Pane, SplitPlacement) -> Bool = { _, _ in true }
    private var restoreLayout: (@MainActor (NavigationDirection, WorkbenchWindowState<Pane>) -> WorkbenchWindowState<Pane>)?
    private var top: [NSViewController] = []
    private var bottom: [NSViewController] = []

    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @SceneStorage private var storedLayout: Data?

    @State private var history: SplitTreeHistory<Pane>
    @State private var hydrated = false
    @State private var activePane: Pane?
    @State private var animating: SplitTree<Pane>?
    @State private var dragSource: (id: UUID, pane: Pane)?
    @State private var closeRequest: Pane?
    @State private var closing: Set<Pane> = []
    @State private var window = WorkbenchWindow<Pane>()

    public init(_ layout: Binding<SplitTree<Pane>>, panes: [Pane], historyDepth: Int = 64, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.init(source: .tree(layout), panes: panes, historyDepth: historyDepth, content: content)
    }

    public init(_ state: Binding<WorkbenchWindowState<Pane>>, panes: [Pane], historyDepth: Int = 64, @ContentBuilder content: @escaping @MainActor (Pane) -> Content) {
        self.init(source: .state(state), panes: panes, historyDepth: historyDepth, content: content)
    }

    public init(
        standard layout: SplitTree<Pane>, storage: String? = "interface.workbench.\(String(reflecting: Pane.self))", historyDepth: Int = 64,
        @ContentBuilder content: @escaping @MainActor (Pane) -> Content
    ) where Pane: Codable & CaseIterable {
        let source = LayoutSource.managed(
            layout, persistence: storage.map { _ in (Self.decodeLayout, Self.encodeLayout) },
            visibilityID: { pane in
                let encoded = Result { try JSONEncoder(outputFormatting: .sortedKeys).encode([pane]) }
                switch encoded {
                case .success(let identity): return CommandID(rawValue: "interface.workbench.visibility.\(identity.base64EncodedString())")
                case .failure(let error):
                    workbenchLogger.warning("Failed to encode workbench pane visibility identity", metadata: ["error": "\(error)"])
                    return nil
                }
            })
        self.init(source: source, panes: Array(Pane.allCases), historyDepth: historyDepth, content: content, storage: storage)
    }

    private init(source: LayoutSource, panes: [Pane], historyDepth: Int, content: @escaping @MainActor (Pane) -> Content, storage: String? = nil) {
        let initial: (tree: SplitTree<Pane>, active: Pane?) =
            switch source {
            case .tree(let binding): (binding.wrappedValue, nil)
            case .state(let binding): (binding.wrappedValue.tree, binding.wrappedValue.activePane)
            case .managed(let tree, _, _): (tree, nil)
            }
        self.source = source
        self.panes = Array(OrderedSet(panes))
        self.content = content
        _storedLayout = SceneStorage(storage ?? "interface.workbench")
        _history = State(initialValue: SplitTreeHistory(initial: initial.tree, maxDepth: historyDepth))
        _activePane = State(initialValue: initial.active)
    }

    private static func decodeLayout(_ data: Data) -> WorkbenchWindowState<Pane>? where Pane: Codable {
        let decoded = Result { try JSONDecoder().decode(WorkbenchWindowState<Pane>.self, from: data) }
        switch decoded {
        case .success(let state): return state
        case .failure(let error):
            workbenchLogger.debug("Ignored undecodable workbench layout", metadata: ["error": "\(error)"])
            return nil
        }
    }

    private static func encodeLayout(_ state: WorkbenchWindowState<Pane>) -> Data? where Pane: Codable {
        let encoded = Result { try JSONEncoder().encode(state) }
        switch encoded {
        case .success(let data): return data
        case .failure(let error):
            workbenchLogger.warning("Failed to encode workbench layout", metadata: ["error": "\(error)"])
            return nil
        }
    }

    public func allowsSplit(_ policy: @escaping @MainActor (Pane, SplitPlacement) -> Bool) -> Self {
        var workbench = self
        workbench.canSplit = policy
        return workbench
    }

    func restoresLayout(_ restore: @escaping @MainActor (NavigationDirection, WorkbenchWindowState<Pane>) -> WorkbenchWindowState<Pane>) -> Self {
        var workbench = self
        workbench.restoreLayout = restore
        return workbench
    }

    public func accessories(top: [NSViewController] = [], bottom: [NSViewController] = []) -> Self {
        var workbench = self
        workbench.top = top
        workbench.bottom = bottom
        return workbench
    }

    // --- [PRESENTATION]

    public var body: some View {
        let available = Set(panes)
        let selected: Pane? =
            switch source {
            case .state(let binding): binding.wrappedValue.activePane
            case .tree, .managed: nil
            }
        let active = selected ?? activePane ?? history.current.visiblePanes.first
        let declared = ForEach(panes, id: \.self) { pane in
            content(pane).environment(\.commandScopeDepth, pane == active ? commandScopeDepth.map { $0 + 1 } : nil).containerValue(\.workbenchPaneID, ConcurrencyExtras.AnyHashableSendable(pane))
        }
        return Group(subviews: declared) { children in mounted(children, available: available) }.onAppear {
            switch (hydrated, source, storedLayout) {
            case (false, .managed(_, let persistence?, _), let data?):
                persistence.decode(data).map { saved in
                    history = SplitTreeHistory(initial: saved.tree.retaining(available.contains), maxDepth: history.maxDepth)
                    activePane = saved.activePane
                } ?? ()
            default: break
            }
            hydrated = true
        }.observeWindow(onChange: { window.window = $0 })
    }

    private func mounted(_ children: SubviewsCollection, available: Set<Pane>) -> some View {
        let identified = children.compactMap { child -> (Pane, Subview)? in (child.containerValues.workbenchPaneID?.base as? Pane).map { id in (id, child) } }
        let entries = OrderedDictionary(identified, uniquingKeysWith: { first, _ in first })
        let panels = Dictionary(uniqueKeysWithValues: entries.compactMap { id, child in child.containerValues.workbenchPanel.map { (id, $0) } })
        let sizes = panels.compactMapValues(\.size)
        window.panels = panels
        let current = WorkbenchWindowState(history.current, activePane: activePane)
        let external = externalState
        let input = LayoutAdmission(panes: available, collapsible: Set(sizes.compactMap { id, size in size.isCollapsible ? id : nil }), desired: external ?? current)
        let tree = input.apply(input.desired.tree)
        let active = current.replacingTree(tree, activating: input.desired.activePane).activePane
        let host = WorkbenchRepresentable(
            tree: tree, activePane: active, motionPolicy: motionPolicy, renderActivity: renderActivity, motion: theme.motion, metrics: metrics, initialSize: theme.panels.fallbackSize,
            animated: animating == tree, sizes: sizes, top: top, bottom: bottom, window: window, onTreeChanged: { next in commit(next) },
            onFocusChanged: { pane in
                let current = externalState?.tree ?? history.current
                publish(history.committing(input.apply(current)), activating: pane)
            }, content: { pane in paneView(pane, entries: entries, tree: tree, isActive: active == pane) })
        let commandTarget = active.flatMap { entries[$0] == nil ? nil : $0 }
        return host.commands(LocalizedStringResource("Panels", bundle: .module)) { commands(tree: tree, active: commandTarget, entries: entries) }.onChange(of: input, initial: true) { _, input in
            let admitted = history.admitting(input.apply)
            let next = admitted.committing(tree)
            let needsPublish = next != history || active != activePane || external.map { $0.tree != tree } == true
            switch needsPublish {
            case true: publish(next, activating: input.desired.activePane)
            case false: ()
            }
        }.task(id: closeRequest) {
            switch closeRequest {
            case let pane?:
                await close(pane)
                closeRequest = closeRequest == pane ? nil : closeRequest
            case nil: break
            }
        }
    }

    private func commands(tree: SplitTree<Pane>, active activePane: Pane?, entries: OrderedDictionary<Pane, Subview>) -> [Command] {
        let panel = activePane.flatMap { entries[$0]?.containerValues.workbenchPanel }
        let canClose = activePane.map { panel?.isPinned != true && !closing.contains($0) } ?? false
        let zoomed = tree.zoomedPane != nil
        let zoomTitle: LocalizedStringResource = zoomed ? LocalizedStringResource("Restore Panel Layout", bundle: .module) : LocalizedStringResource("Zoom Panel", bundle: .module)

        let mirrored = layoutDirection == .rightToLeft
        let extensions: [(id: CommandID, title: LocalizedStringResource, key: KeyEquivalent, direction: MoveCommandDirection)] = [
            ("interface.workbench.extend-left", LocalizedStringResource("Extend Panel Left", bundle: .module), .leftArrow, mirrored ? .right : .left),
            ("interface.workbench.extend-right", LocalizedStringResource("Extend Panel Right", bundle: .module), .rightArrow, mirrored ? .left : .right),
            ("interface.workbench.extend-up", LocalizedStringResource("Extend Panel Up", bundle: .module), .upArrow, .up),
            ("interface.workbench.extend-down", LocalizedStringResource("Extend Panel Down", bundle: .module), .downArrow, .down)
        ]
        let extended = { @MainActor (tree: SplitTree<Pane>, direction: MoveCommandDirection) in
            activePane.map { tree.resizing($0, toward: direction, by: metrics.dividerAccessibilityStep, in: SplitTree<Pane>.unitBounds) } ?? tree
        }
        let extendCommands = extensions.map { id, title, key, direction in
            Command(id, title, shortcut: KeyboardShortcut(key, modifiers: [.control, .command]), isEnabled: extended(tree, direction) != tree, recordsRecent: false) {
                commit(extended(history.current, direction), animated: true)
            }.targeting(activePane)
        }
        let layoutCommands: [Command] =
            [
                Command("interface.workbench.close", LocalizedStringResource("Close Panel", bundle: .module), systemImage: "xmark", isEnabled: canClose) {
                    switch activePane {
                    case let pane?: await close(pane)
                    case nil: break
                    }
                }.targeting(activePane),
                Command(
                    "interface.workbench.zoom", zoomTitle, systemImage: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    isEnabled: activePane != nil && tree.count > 1
                ) { commit(history.current.settingZoom(zoomed ? nil : activePane)) }.targeting(activePane),
                Command("interface.workbench.equalize", LocalizedStringResource("Equalize Panels", bundle: .module), systemImage: "rectangle.split.2x1", isEnabled: tree != tree.equalized()) {
                    commit(history.current.equalized(), animated: true)
                },
                Command("interface.workbench.undo-layout", LocalizedStringResource("Undo Layout Change", bundle: .module), systemImage: "arrow.uturn.backward", isEnabled: history.canUndo) {
                    switch history.undoing() {
                    case let previous?: publish(previous, traversing: .back)
                    case nil: break
                    }
                },
                Command("interface.workbench.redo-layout", LocalizedStringResource("Redo Layout Change", bundle: .module), systemImage: "arrow.uturn.forward", isEnabled: history.canRedo) {
                    switch history.redoing() {
                    case let next?: publish(next, traversing: .forward)
                    case nil: break
                    }
                },
                Command("interface.workbench.previous", LocalizedStringResource("Previous Panel", bundle: .module), isEnabled: tree.visiblePanes.count > 1) {
                    publish(history, activating: history.current.orderedNeighbor(of: activePane, direction: .back))
                }.targeting(activePane),
                Command("interface.workbench.next", LocalizedStringResource("Next Panel", bundle: .module), isEnabled: tree.visiblePanes.count > 1) {
                    publish(history, activating: history.current.orderedNeighbor(of: activePane, direction: .forward))
                }.targeting(activePane)
            ] + extendCommands
        switch source {
        case .managed(let standard, _, let visibilityID):
            let canInsert = tree.isEmpty || tree.insertion(beside: activePane, allows: canSplit) != nil
            let visible = Set(tree.settingZoom(nil).visiblePanes)
            let panes = Set(tree.leaves)
            let reset = Command("interface.workbench.reset-layout", LocalizedStringResource("Reset Panel Layout", bundle: .module), systemImage: "arrow.counterclockwise", isEnabled: tree != standard)
            { commit(standard) }
            return layoutCommands + [reset]
                + entries.compactMap { pane, child in
                    let panel = child.containerValues.workbenchPanel
                    let title = String(localized: panel?.title ?? "\(String(describing: pane))")
                    let hides = visible.contains(pane)
                    let label: LocalizedStringResource = hides ? LocalizedStringResource("Hide \(title)", bundle: .module) : LocalizedStringResource("Show \(title)", bundle: .module)
                    let enabled = hides ? panel?.isPinned != true && !closing.contains(pane) : panes.contains(pane) || canInsert
                    return visibilityID(pane).map { id in
                        Command(id, label, systemImage: panel?.systemImage, isEnabled: enabled) {
                            switch hides {
                            case true: await close(pane)
                            case false: commit(history.current.revealing(pane, beside: activePane, allows: canSplit), activating: pane)
                            }
                        }.targeting(hides)
                    }
                }
        case .tree, .state: return layoutCommands
        }
    }

    private func paneView(_ pane: Pane, entries: OrderedDictionary<Pane, Subview>, tree: SplitTree<Pane>, isActive: Bool) -> some View {
        let content = entries[pane]
        return WorkbenchPaneView(
            descriptor: content?.containerValues.workbenchPanel, content: content, isActive: isActive,
            onActivate: {
                window.requestFocus?(pane)
                publish(history, activating: pane)
            }, onClose: { closeRequest = pane },
            onMoveFocus: { direction in
                switch window.neighbor?(pane, direction) {
                case let target?: publish(history, activating: target)
                case nil: break
                }
            },
            drag: {
                let id = UUID()
                dragSource = (id, pane)
                return SplitDropPayload(id: id)
            }, acceptsDrop: { id, zone in dragSource.map { source in source.id == id && canMove(source.pane, onto: pane, zone: zone, in: history.current) } ?? false },
            onDrop: { id, zone in
                switch dragSource {
                case let source? where source.id == id:
                    dragSource = nil
                    move(source.pane, onto: pane, zone: zone)
                default: break
                }
            },
            destinations: tree.leaves.filter { $0 != pane }.compactMap { id in entries[id].map { child in (id: id, title: child.containerValues.workbenchPanel?.title ?? "\(String(describing: id))") }
            }, canMove: { target, zone in canMove(pane, onto: target, zone: zone, in: history.current) }, move: { target, zone in move(pane, onto: target, zone: zone) })
    }

    // --- [LAYOUT]

    private func commit(_ next: SplitTree<Pane>, activating pane: Pane? = nil, animated: Bool = false) {
        let available = Set(panes)
        let update = history.committing(next.retaining(available.contains))
        animating = animated ? update.current : nil
        publish(update, activating: pane)
    }

    private func publish(_ next: SplitTreeHistory<Pane>, activating pane: Pane? = nil, traversing direction: NavigationDirection? = nil) {
        let proposed = WorkbenchWindowState(history.current, activePane: activePane).replacingTree(next.current, activating: pane)
        history = next
        let state = direction.flatMap { restoreLayout?($0, proposed) } ?? proposed
        activePane = state.activePane
        switch source {
        case .tree(let binding): binding.commit(next.current)
        case .state(let binding): binding.commit(state)
        case .managed(_, let persistence?, _) where hydrated: persistence.encode(state).map { $storedLayout.commit($0) } ?? ()
        case .managed: break
        }
    }

    private var externalState: WorkbenchWindowState<Pane>? {
        switch source {
        case .tree(let binding): WorkbenchWindowState(binding.wrappedValue, activePane: activePane)
        case .state(let binding): binding.wrappedValue
        case .managed: nil
        }
    }

    private func canMove(_ pane: Pane, onto target: Pane, zone: SplitDropZone, in tree: SplitTree<Pane>) -> Bool {
        pane != target && tree.contains(pane) && tree.contains(target) && (zone.placement.map { canSplit(target, $0) } ?? true)
    }

    private func move(_ pane: Pane, onto target: Pane, zone: SplitDropZone) {
        let current = history.current
        let next: SplitTree<Pane>? =
            switch (canMove(pane, onto: target, zone: zone, in: current), zone.placement) {
            case (true, let placement?): current.removing(pane).inserting(pane, relativeTo: target, placement: placement)
            case (true, nil): current.swapping(pane, with: target)
            case (false, _): nil
            }
        switch next {
        case let tree?: commit(tree.revealing(pane), activating: pane)
        case nil: break
        }
    }

    private func close(_ pane: Pane) async {
        switch (history.current.contains(pane), closing.contains(pane)) {
        case (true, false):
            closing.insert(pane)
            defer { closing.remove(pane) }
            switch await window.permitsClose(pane, overlays: overlays) && history.current.contains(pane) {
            case true: commit(history.current.removing(pane))
            case false: ()
            }
        case (false, _), (true, true): break
        }
    }
}

private struct WorkbenchPaneView<Pane: Hashable & Sendable>: View {
    let descriptor: PanelDescriptor?
    let content: Subview?
    let isActive: Bool
    let onActivate: @MainActor () -> Void
    let onClose: @MainActor () -> Void
    let onMoveFocus: @MainActor (MoveCommandDirection) -> Void
    let drag: @MainActor () -> SplitDropPayload
    let acceptsDrop: @MainActor (UUID, SplitDropZone) -> Bool
    let onDrop: @MainActor (UUID, SplitDropZone) -> Void
    let destinations: [(id: Pane, title: LocalizedStringResource)]
    let canMove: @MainActor (Pane, SplitDropZone) -> Bool
    let move: @MainActor (Pane, SplitDropZone) -> Void

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @FocusState private var isHeaderFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            descriptor.map(header)
            Group {
                switch content {
                case let content?: content
                case nil: ProgressView(LocalizedStringResource("Loading", bundle: .module))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.focusable(interactions: .activate).focusSection().onMoveCommand(perform: onMoveFocus).modifier(WorkbenchZoneDrop(validate: acceptsDrop, perform: onDrop))
    }

    private func header(_ panel: PanelDescriptor) -> some View {
        let closeTitle = PanelDescriptor.closeTitle(panel.title)
        let isHeaderActive = isActive && appearsActive
        return HStack(spacing: metrics.headerItemSpacing ?? theme.spacing.sm) {
            Button(action: onActivate) {
                HStack(spacing: metrics.headerLabelSpacing ?? theme.spacing.xs) {
                    panel.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
                    Text(panel.title).lineLimit(1)
                    panel.isDirty ? Image(systemName: "circle.fill").font(.system(size: theme.controls.dirtyIndicatorSize)).accessibilityLabel(Text("Unsaved Changes", bundle: .module)) : nil
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.plain).focused($isHeaderFocused).focusEffectDisabled().focusVisibleRing(isFocused: isHeaderFocused).draggable(SplitDropPayload.self) { drag() }

            panel.isPinned ? Image(systemName: "pin.fill").accessibilityLabel(Text("Pinned", bundle: .module)) : nil
            panel.isPinned ? nil : Button(action: onClose) { Image(systemName: "xmark").accessibilityLabel(Text(closeTitle)) }.buttonStyle(.borderless).help(Text(closeTitle))
        }.font(theme.typography.caption).padding(.horizontal, metrics.headerHorizontalPadding ?? theme.spacing.sm).padding(.vertical, metrics.headerVerticalPadding ?? theme.spacing.xs).surface(
            .material(.bar), in: Rectangle()
        ).foregroundStyle(isHeaderActive ? theme.colors.primary : theme.colors.secondary).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity).contextMenu {
            panel.isPinned ? nil : Button(closeTitle, action: onClose)
            destinations.isEmpty
                ? nil
                : Menu(LocalizedStringResource("Move Panel", bundle: .module)) {
                    ForEach(destinations, id: \.id) { target in
                        Menu(target.title) { ForEach(SplitDropZone.allCases.filter { canMove(target.id, $0) }, id: \.self) { zone in Button(zone.menuTitle) { move(target.id, zone) } } }
                    }
                }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var workbenchPaneID: ConcurrencyExtras.AnyHashableSendable? }

extension EnvironmentValues { @Entry public var workbenchMetrics: WorkbenchMetrics = .standard }

extension View { public func workbenchMetrics(_ metrics: WorkbenchMetrics) -> some View { environment(\.workbenchMetrics, metrics) } }
