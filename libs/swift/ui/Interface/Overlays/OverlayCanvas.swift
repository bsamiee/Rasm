import AppKit
import Foundation
import Observation
import OrderedCollections
public import SwiftUI
import Windowing

// --- [TYPES] -----------------------------------------------------------------------------

private enum OverlayWindowMode: Equatable {
    case inactive
    case displayOnly
    case withoutKeyboard
    case withKeyboard
}

private enum OverlayCardPhase: Equatable {
    case waiting
    case entering(activation: UUID, refresh: UUID?)
    case restoring(activation: UUID, refresh: UUID?)
    case leaving
}

private enum OverlayCardVisibility: Equatable {
    case hidden
    case entering(UUID)
    case shown(UUID)

    var contentID: UUID? {
        switch self {
            case .hidden: nil
            case .entering(let id), .shown(let id): id
        }
    }
}

// --- [CONSTANTS] -------------------------------------------------------------------------

private let overlayAnimation = Animation.easeOut(duration: 0.18)

// --- [MODELS] ----------------------------------------------------------------------------

private struct OverlayCardFocus: Equatable {
    let activation: UUID
    let mode: OverlayWindowMode
}

private struct OverlayCardPosition: LayoutValueKey {
    static let defaultValue: Self? = nil

    let id: UUID
    let slot: UUID
    let isDeparting: Bool
}

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor @Observable private final class OverlayWindowActivity {
    // --- [ACTIVITY]

    @ObservationIgnored private weak var controller: OverlayController?
    @ObservationIgnored private weak var lastMountedController: OverlayController?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var closeRefresh: Task<Void, Never>?
    @ObservationIgnored private var wasVisible = false
    @ObservationIgnored private var appeared = false
    @ObservationIgnored private var scenePhase = ScenePhase.inactive
    private(set) var mount: UUID?
    private(set) var mode = OverlayWindowMode.inactive

    isolated deinit {
        closeRefresh?.cancel()
        if let mount { controller?.detach(mount) }
    }

    func bind(_ controller: OverlayController) {
        guard controller !== self.controller else { return }
        release(restoreUnderlayFocus: false)
        self.controller = controller
        claim()
    }

    func connect(_ window: NSWindow?) {
        guard window !== self.window || (window == nil && !observers.isEmpty) else { return }
        release(restoreUnderlayFocus: true)
        closeRefresh?.cancel()
        closeRefresh = nil
        observers.removeAll()
        self.window = window
        guard let window else {
            refreshActivity()
            return
        }

        let center = NotificationCenter.default
        let application = NSApplication.shared
        let refresh: @MainActor () -> Void = { [weak self, weak window] in
            guard let self, let window, window === self.window else { return }
            refreshActivity()
        }
        observers = [
            center.addObserver(of: window, for: .didBecomeKey) { _ in refresh() },
            center.addObserver(of: window, for: .didResignKey) { _ in refresh() },
            center.addObserver(of: window, for: .didChangeOcclusionState) { _ in refresh() },
            center.addObserver(of: window, for: .didUpdate) { [weak self] _ in
                if self?.wasVisible == false { refresh() }
            },
            center.addObserver(of: window, for: .willClose) { [weak self, weak window] _ in
                guard let self, let window, window === self.window, closeRefresh == nil else { return }
                closeRefresh = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    closeRefresh = nil
                    refresh()
                }
                refreshActivity()
            },
            center.addObserver(of: application, for: .didBecomeActive) { _ in refresh() },
            center.addObserver(of: application, for: .didResignActive) { _ in refresh() },
        ]
        refreshActivity()
        claim()
    }

    func setScenePhase(_ phase: ScenePhase) {
        scenePhase = phase
        refreshActivity()
    }

    private func refreshActivity() {
        let window = self.window
        wasVisible = window?.isVisible == true
        guard closeRefresh == nil, let window, wasVisible, window.occlusionState.contains(.visible) else {
            setMode(.inactive)
            return
        }
        let nonactivating = (window as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
        let applicationActive = NSApplication.shared.isActive
        if window.isKeyWindow, nonactivating || applicationActive {
            setMode(.withKeyboard)
        } else if !window.canBecomeKey, nonactivating || (applicationActive && scenePhase == .active) {
            setMode(window.ignoresMouseEvents ? .displayOnly : .withoutKeyboard)
        } else {
            setMode(.inactive)
        }
    }

    private func setMode(_ mode: OverlayWindowMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        if let mount { controller?.setActive(mode != .inactive, clickThrough: mode == .displayOnly, mount: mount) }
    }

    func setAppeared(_ appeared: Bool) {
        self.appeared = appeared
        if appeared {
            claim()
        } else {
            release(restoreUnderlayFocus: true)
        }
    }

    func claim() {
        guard appeared, window != nil, mount == nil, let controller, controller.canAttach else { return }
        let mount = UUID()
        self.mount = mount
        lastMountedController = controller
        controller.attach(mount, active: mode != .inactive, clickThrough: mode == .displayOnly)
    }

    func scopedController(_ controller: OverlayController) -> OverlayController? {
        guard lastMountedController === controller, controller.mount == mount else { return nil }
        return controller
    }

    private func release(restoreUnderlayFocus: Bool) {
        let previousController = controller
        let previousMount = mount
        self.mount = nil
        if restoreUnderlayFocus {
            restoreFocus()
            returnFocus = nil
        }
        if let previousMount { previousController?.detach(previousMount) }
    }

    // --- [FOCUS]

    @ObservationIgnored private weak var returnFocus: NSView?

    func captureFocus() {
        guard returnFocus == nil, let window, let responder = window.firstResponder as? NSView else { return }
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            returnFocus = editor.delegate as? NSView
        } else {
            returnFocus = responder
        }
    }

    func restoreFocus() {
        guard mode == .withKeyboard, let window, window.isVisible, window.isKeyWindow, let target = returnFocus else { return }
        returnFocus = nil
        guard unsafe target.window === window, target.acceptsFirstResponder, !target.isHiddenOrHasHiddenAncestor else { return }
        _ = window.makeFirstResponder(target)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var overlayEntry: OverlayEntry?

    public var overlayHandle: OverlayHandle? { overlayEntry?.handle }
}

@MainActor public struct OverlayCanvas<Content: View>: View {
    @State private var localController = OverlayController()
    private let controller: OverlayController?
    private let content: Content

    public init(controller: OverlayController? = nil, @ContentBuilder content: () -> Content) {
        self.controller = controller
        self.content = content()
    }

    public var body: some View {
        MountedOverlayCanvas(controller: controller ?? localController, content: content)
    }
}

private struct MountedOverlayCanvas<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var activity = OverlayWindowActivity()
    @State private var disablesContent = false
    let controller: OverlayController
    let content: Content

    var body: some View {
        let mount = activity.mount.flatMap { $0 == controller.mount ? $0 : nil }
        let modal = mount.flatMap { _ in controller.isWindowActive ? controller.modal : nil }
        let modalMount = modal == nil ? nil : mount
        content
            .disabled(modalMount != nil && disablesContent)
            .allowsHitTesting(modalMount == nil)
            .accessibilityHidden(modalMount != nil)
            .overlay {
                if let mount {
                    layers(mount: mount, modal: modal)
                        .id(mount)
                }
            }
            .environment(activity.scopedController(controller))
            .onContainingWindowChange { window in
                activity.connect(window)
            }
            .onExitCommand(perform: exitAction(mount))
            .onChange(of: scenePhase, initial: true) { activity.setScenePhase(scenePhase) }
            .onChange(of: ObjectIdentifier(controller), initial: true) { activity.bind(controller) }
            .onChange(of: modalMount, initial: true) { _, modalMount in
                if modalMount != nil { activity.captureFocus() }
                disablesContent = modalMount != nil
            }
            .onChange(of: activity.mode == .withKeyboard && !disablesContent) { _, canRestore in
                if canRestore, modalMount == nil { activity.restoreFocus() }
            }
            .onAppear { activity.setAppeared(true) }
            .onChange(of: controller.mount) { _, mount in
                if mount == nil { activity.claim() }
            }
            .onDisappear { activity.setAppeared(false) }
    }

    private func exitAction(_ mount: UUID?) -> (() -> Void)? {
        guard activity.mode == .withKeyboard, let mount, let entry = controller.top, entry.configuration.allowsInteractiveDismissal else { return nil }
        return {
            guard activity.mode == .withKeyboard, controller.top === entry else { return }
            controller.exit(entry, mount: mount)
        }
    }

    private func layers(mount: UUID, modal: OverlayEntry?) -> some View {
        var stacks: [OverlayConfiguration.Placement: [(slot: UUID, entries: [OverlayEntry])]] = [:]
        var modals: [OverlayEntry] = []
        for (slot, entries) in controller.slots {
            var placements: [OverlayConfiguration.Placement: [OverlayEntry]] = [:]
            for entry in entries {
                if entry.configuration.interaction.isModal {
                    modals.append(entry)
                } else {
                    placements[entry.configuration.alignment, default: []].append(entry)
                }
            }
            for (placement, cards) in placements {
                stacks[placement, default: []].append((slot, cards))
            }
        }
        let (backdropOwner, disablesBackdropAnimations) = controller.backdrop
        return ZStack {
            ForEach(OverlayConfiguration.Placement.allCases, id: \.self) { placement in
                if let rows = stacks[placement] {
                    OverlayStackLayout(alignment: placement.alignment) {
                        ForEach(rows, id: \.slot) { row in
                            ForEach(row.entries) { entry in
                                OverlayCard(
                                    controller: controller,
                                    entry: entry,
                                    slot: row.slot,
                                    mount: mount,
                                    blocked: modal != nil,
                                    focusMode: .inactive,
                                )
                            }
                        }
                    }
                }
            }
            ZStack {
                if let backdropOwner, case .modal(let backdrop, _) = backdropOwner.configuration.interaction {
                    backdrop
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .motionAnimation(overlayAnimation, value: backdropOwner?.id)
            .transaction(value: backdropOwner?.id) { transaction in
                guard disablesBackdropAnimations else { return }
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
            .zIndex(2)
            if let modal, case .modal(_, let dismissOnBackdrop) = modal.configuration.interaction {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard dismissOnBackdrop, controller.modal === modal else { return }
                        controller.exit(modal, mount: mount)
                    }
                    .accessibilityHidden(true)
                    .zIndex(2)
            }
            ForEach(modals) { entry in
                OverlayStackLayout(alignment: entry.configuration.alignment.alignment) {
                    OverlayCard(
                        controller: controller,
                        entry: entry,
                        slot: entry.id,
                        mount: mount,
                        blocked: modal !== entry,
                        focusMode: disablesContent ? activity.mode : .inactive,
                    )
                }
                .zIndex(backdropOwner === entry ? 3 : 1)
            }
        }
    }
}

private struct OverlayCard: View {
    @Environment(\.motionPreference) private var motionPreference
    @FocusState private var keyboardFocus: Bool
    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocus: Bool
    @State private var visibility = OverlayCardVisibility.hidden
    @State private var appeared: UUID?
    @State private var footprint: CGSize?
    @State private var hovered = false

    let controller: OverlayController
    let entry: OverlayEntry
    let slot: UUID
    let mount: UUID
    let blocked: Bool
    let focusMode: OverlayWindowMode

    var body: some View {
        let state = entry.handle.state
        let modal = entry.configuration.interaction.isModal
        let contentID = visibility.contentID
        let appearedContent = appeared == contentID ? appeared : nil
        let installed = entry.isInstalled
        let exposed = controller.isWindowActive && appearedContent != nil && state.isLive && installed && !blocked
        let interactive = exposed && entry.configuration.interaction.acceptsInput
        let activation = controller.windowActivation
        let focus: OverlayCardFocus? =
            if interactive, modal, focusMode != .inactive, let activation {
                OverlayCardFocus(activation: activation, mode: focusMode)
            } else {
                nil
            }
        let completedEntrance: UUID? =
            if installed, case .shown(let id) = visibility, appearedContent == id { id } else { nil }
        let phase: OverlayCardPhase =
            switch (state, activation) {
                case (.presenting, let activation?): .entering(activation: activation, refresh: entry.refreshRevision)
                case (.presented, let activation?): .restoring(activation: activation, refresh: entry.refreshRevision)
                case (.dismissing, _): .leaving
                case (.queued, _), (.presenting, nil), (.presented, nil), (.finished, _): .waiting
            }
        let disablesAnimations =
            switch phase {
                case .entering: entry.entranceDisablesAnimations
                case .leaving: entry.exitDisablesAnimations
                case .waiting, .restoring: true
            }
        let animated = motionPreference == .system && !disablesAnimations
        ZStack {
            if let contentID {
                card(modal: modal, interactive: interactive)
                    .environment(\.overlayEntry, entry)
                    .environment(controller)
                    .onAppear {
                        guard visibility.contentID == contentID else { return }
                        appeared = contentID
                        controller.install(entry, mount: mount)
                    }
                    .onDisappear {
                        if appeared == contentID { appeared = nil }
                    }
                    .onAdmittedHover { hovered = $0 }
                    .onGeometryChange(for: CGSize.self, of: \.size) { footprint = $0 }
                    .id(contentID)
                    .transition(animated ? entry.configuration.transition : AnyTransition(IdentityTransition()))
            }
        }
        .frame(minWidth: contentID == nil ? footprint?.width : nil, minHeight: contentID == nil ? footprint?.height : nil)
        .disabled(!interactive)
        .allowsHitTesting(interactive)
        .accessibilityHidden(!exposed)
        .onChange(of: phase, initial: true) { _, phase in
            var transaction = Transaction(animation: animated ? overlayAnimation : nil)
            transaction.disablesAnimations = disablesAnimations || motionPreference == .disabled
            let next: OverlayCardVisibility
            switch phase {
                case .waiting:
                    guard !entry.isInstalled, visibility != .hidden else { return }
                    next = .hidden
                case .entering, .restoring:
                    if let id = visibility.contentID {
                        if appeared == id { controller.install(entry, mount: mount) }
                        return
                    }
                    guard controller.prepare(entry, mount: mount) else { return }
                    let id = UUID()
                    if case .entering = phase {
                        next = .entering(id)
                        transaction.addAnimationCompletion(criteria: .removed) {
                            if visibility == .entering(id) { visibility = .shown(id) }
                        }
                    } else {
                        next = .shown(id)
                    }
                case .leaving:
                    next = .hidden
                    transaction.addAnimationCompletion(criteria: .removed) {
                        controller.didRemove(entry, mount: mount)
                    }
            }
            withTransaction(transaction) { visibility = next }
        }
        .onChange(of: completedEntrance) { _, id in
            if let id, appeared == id, visibility == .shown(id) { controller.didPresent(entry, mount: mount) }
        }
        .onChange(of: interactive && hovered ? activation : nil) { _, activation in
            controller.hover(activation != nil, over: entry, mount: mount)
        }
        .onChange(of: focus) { previous, focus in
            guard let focus,
                entry.isInstalled, let appeared, visibility.contentID == appeared,
                controller.mount == mount, controller.windowActivation == focus.activation,
                controller.isWindowActive, controller.modal === entry, entry.handle.state.isLive
            else {
                keyboardFocus = false
                accessibilityFocus = false
                return
            }
            if previous?.activation != focus.activation { accessibilityFocus = true }
            keyboardFocus = focus.mode == .withKeyboard
        }
        .layoutValue(key: OverlayCardPosition.self, value: OverlayCardPosition(id: entry.id, slot: slot, isDeparting: phase == .leaving))
    }

    @ViewBuilder private func card(modal: Bool, interactive: Bool) -> some View {
        let content = entry.content()
            .background {
                if modal {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(modal ? .isModal : [])
            .accessibilityFocused($accessibilityFocus)
            .focusable(modal && interactive && focusMode == .withKeyboard)
            .focused($keyboardFocus)
        if entry.configuration.interaction.acceptsInput, entry.configuration.allowsInteractiveDismissal {
            content.accessibilityAction(.escape) { controller.exit(entry, mount: mount) }
        } else {
            content
        }
    }
}

private struct OverlayStackLayout: Layout {
    // --- [MEASUREMENT]

    private typealias Card = (view: LayoutSubview, position: OverlayCardPosition)
    private typealias MeasuredCard = (id: UUID, dimensions: ViewDimensions)

    struct Placement {
        let frame: CGRect
        let proposal: ProposedViewSize
    }

    private struct Row {
        let cards: [Card]
        let spacing: ViewSpacing
        let flexibility: CGFloat
    }

    private struct MeasuredRow {
        let cards: [MeasuredCard]
        let proposal: ProposedViewSize
        let above: CGFloat
        let below: CGFloat

        var height: CGFloat { above + below }
    }

    private struct AlignmentExtents {
        private var maxima: (before: CGFloat, after: CGFloat)?

        var before: CGFloat { maxima?.before ?? 0 }
        var after: CGFloat { maxima?.after ?? 0 }

        mutating func include(_ guide: CGFloat, in size: CGFloat) {
            let remainder = size - guide
            if let maxima {
                let before = maxima.before < guide ? guide : maxima.before
                let after = maxima.after < remainder ? remainder : maxima.after
                self.maxima = (before, after)
            } else {
                maxima = (guide, remainder)
            }
        }
    }

    let alignment: Alignment

    func makeCache(subviews _: Subviews) -> [UUID: Placement] { [:] }

    func updateCache(_ cache: inout [UUID: Placement], subviews: Subviews) {
        let retained = Set(subviews.compactMap { $0[OverlayCardPosition.self]?.id })
        cache = cache.filter { placement in retained.contains(placement.key) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout [UUID: Placement]) -> CGSize {
        let width = proposal.width.flatMap { extent in extent.isFinite ? extent : nil } ?? 0
        let height = proposal.height.flatMap { extent in extent.isFinite ? extent : nil } ?? 0
        return CGSize(width: width, height: height)
    }

    private func measure(_ rows: [Row], in width: CGFloat, height: CGFloat) -> [MeasuredRow] {
        let indices = rows.indices.sorted { left, right in rows[left].flexibility < rows[right].flexibility }
        var remaining = height
        var measured = [MeasuredRow?](repeating: nil, count: rows.count)
        let guide = alignment.vertical
        for (offset, index) in indices.enumerated() {
            let proposal = ProposedViewSize(width: width, height: max(0, remaining) / CGFloat(rows.count - offset))
            let cards: [MeasuredCard] = rows[index].cards.map { card in (card.position.id, card.view.dimensions(in: proposal)) }
            let extents = cards.reduce(into: AlignmentExtents()) { extents, card in
                extents.include(card.dimensions[guide], in: card.dimensions.height)
            }
            let row = MeasuredRow(cards: cards, proposal: proposal, above: extents.before, below: extents.after)
            measured[index] = row
            remaining -= row.height
        }
        return measured.compactMap(\.self)
    }

    // --- [PLACEMENT]

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout [UUID: Placement]) {
        let cards: [Card] = subviews.compactMap { view in
            view[OverlayCardPosition.self].map { (view, $0) }
        }
        let active = cards.filter { card in !card.position.isDeparting || cache[card.position.id] == nil }
        let grouped = OrderedDictionary(grouping: active, by: \.position.slot).values
        let minimum = ProposedViewSize(width: bounds.width, height: 0)
        let maximum = ProposedViewSize(bounds.size)
        let rows = grouped.map { cards in
            let spacing = cards.reduce(into: ViewSpacing.zero) { spacing, card in spacing.formUnion(card.view.spacing) }
            guard grouped.count > 1 else { return Row(cards: cards, spacing: spacing, flexibility: 0) }
            let minHeight = cards.lazy.map { card in card.view.sizeThatFits(minimum).height }.max() ?? 0
            let maxHeight = cards.lazy.map { card in card.view.sizeThatFits(maximum).height }.max() ?? 0
            return Row(cards: cards, spacing: spacing, flexibility: maxHeight - minHeight)
        }
        let gaps = zip(rows, rows.dropFirst()).map { row, next in row.spacing.distance(to: next.spacing, along: .vertical) }
        let spacing = gaps.reduce(0, +)
        let measured = measure(rows, in: bounds.width, height: bounds.height - spacing)
        cachePlacements(measured, gaps: gaps, in: bounds.size, cache: &cache)

        for card in cards {
            guard let placement = cache[card.position.id] else { continue }
            let origin = CGPoint(x: bounds.minX + placement.frame.minX, y: bounds.minY + placement.frame.minY)
            card.view.place(at: origin, anchor: .topLeading, proposal: placement.proposal)
        }
    }

    private func cachePlacements(_ rows: [MeasuredRow], gaps: [CGFloat], in size: CGSize, cache: inout [UUID: Placement]) {
        let horizontal = alignment.horizontal
        let vertical = alignment.vertical
        var extents = AlignmentExtents()
        var height = gaps.reduce(CGFloat.zero, +)
        for row in rows {
            height += row.height
            for card in row.cards {
                extents.include(card.dimensions[horizontal], in: card.dimensions.width)
            }
        }
        let x: CGFloat = horizontal == .leading ? 0 : (horizontal == .trailing ? 1 : 0.5)
        let y: CGFloat = vertical == .top ? 0 : (vertical == .bottom ? 1 : 0.5)
        let alignedX = (size.width - extents.before - extents.after) * x + extents.before
        var top = (size.height - height) * y
        for (index, row) in rows.enumerated() {
            for (id, dimensions) in row.cards {
                let origin = CGPoint(x: alignedX - dimensions[horizontal], y: top + row.above - dimensions[vertical])
                let frame = CGRect(origin: origin, size: CGSize(width: dimensions.width, height: dimensions.height))
                cache[id] = Placement(frame: frame, proposal: row.proposal)
            }
            top += row.height + (index < gaps.count ? gaps[index] : 0)
        }
    }
}
