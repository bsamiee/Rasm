import AppKit
import Appearance
public import Foundation
import Interaction
import Motion
import Observation
import OrderedCollections
public import Pointer
public import SwiftUI
import SwiftUINavigation
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

private enum OverlayWindowMode: Equatable {
    case inactive
    case displayOnly
    case withoutKeyboard
    case withKeyboard
}

private enum OverlayCardPhase: Equatable {
    case waiting
    case entering(activation: UInt64, revision: UInt64?)
    case restoring(activation: UInt64, revision: UInt64?)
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

// --- [CONSTANTS] -----------------------------------------------------------------------

private let tooltipWatchdogDuration: Duration = .seconds(10)

// --- [MODELS] --------------------------------------------------------------------------

private struct OverlayCardFocus: Equatable {
    let activation: UInt64
    let mode: OverlayWindowMode
}

private struct OverlayCardPosition: LayoutValueKey {
    static let defaultValue: Self? = nil

    let id: UUID
    let slot: UUID
    let isDeparting: Bool
}

public struct OverlayCanvasClip: Sendable {
    public static let maximumExtent: CGFloat = 65_536

    public static func clamp(_ size: CGSize) -> CGSize {
        CGSize(
            width: size.width.isFinite ? min(max(0, size.width), maximumExtent) : maximumExtent,
            height: size.height.isFinite ? min(max(0, size.height), maximumExtent) : maximumExtent,
        )
    }

    public static func clamp(_ value: CGFloat?) -> CGFloat {
        guard let value, value.isFinite else { return 0 }
        return min(max(0, value), maximumExtent)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
final class OverlayEntry: Identifiable {
    nonisolated let id: UUID
    let lane: OverlayLane
    let band: OverlayBand
    let backend: OverlayBackend
    let layout: OverlayLayout
    let transition: OverlayReplacementTransition
    let interaction: OverlayInteraction
    let gesture: OverlayGesture?
    let allowsInteractiveDismissal: Bool
    let requiresTwoStageEscape: Bool
    let panelProfileOverride: PanelProfile?
    let context: OverlayPresentationContext
    let refreshSource: (@MainActor (OverlayInstallation) -> OverlayRefreshResult)?
    let closeVeto: OverlayCloseVeto?
    private let contentStorage: @MainActor () -> AnyView

    init<Content: View>(
        id: UUID,
        lane: OverlayLane,
        band: OverlayBand,
        backend: OverlayBackend,
        layout: OverlayLayout,
        transition: OverlayReplacementTransition,
        interaction: OverlayInteraction,
        gesture: OverlayGesture?,
        allowsInteractiveDismissal: Bool,
        requiresTwoStageEscape: Bool,
        panelProfileOverride: PanelProfile?,
        context: OverlayPresentationContext,
        refreshSource: (@MainActor (OverlayInstallation) -> OverlayRefreshResult)?,
        closeVeto: OverlayCloseVeto?,
        content: @escaping @MainActor () -> Content,
    ) {
        self.id = id
        self.lane = lane
        self.band = band
        self.backend = backend
        self.layout = layout
        self.transition = transition
        self.interaction = interaction
        self.gesture = gesture
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.requiresTwoStageEscape = requiresTwoStageEscape
        self.panelProfileOverride = panelProfileOverride
        self.context = context
        self.refreshSource = refreshSource
        self.closeVeto = closeVeto
        self.contentStorage = { AnyView(content()) }
    }

    var renderedContent: some View {
        contentStorage()
    }
}

@MainActor
@Observable
private final class OverlayHostSession {
    @ObservationIgnored private weak var controller: OverlayController?
    @ObservationIgnored private weak var mountedController: OverlayController?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var appeared = false
    @ObservationIgnored private var scenePhase = ScenePhase.inactive
    @ObservationIgnored private var windowState = WindowState.detached

    private(set) var mountID: UUID?
    private(set) var mode = OverlayWindowMode.inactive

    isolated deinit {
        if let mountID {
            controller?.detach(mountID)
        }
    }

    func bind(_ controller: OverlayController) {
        guard controller !== self.controller else { return }
        release()
        self.controller = controller
        claim()
    }

    func setAppeared(_ appeared: Bool) {
        self.appeared = appeared
        if appeared {
            claim()
        } else {
            release()
        }
    }

    func setScenePhase(_ phase: ScenePhase) {
        scenePhase = phase
        refreshActivity()
    }

    func connectWindow(_ window: NSWindow?) {
        self.window = window
        self.windowState =
            window.map { target in
                WindowObserver.existing(for: target)?.state ?? WindowState(window: target)
            } ?? .detached
        refreshActivity()
        claim()
    }

    func updateWindowState(_ state: WindowState) {
        windowState = state
        refreshActivity()
        claim()
    }

    func claim() {
        guard appeared, window != nil, mountID == nil, let controller, controller.canAttach else { return }
        let id = UUID()
        mountID = id
        mountedController = controller
        controller.attach(id, active: mode != .inactive, clickThrough: mode == .displayOnly)
    }

    func scopedController(_ controller: OverlayController) -> OverlayController? {
        guard mountedController === controller, controller.mountID == mountID else { return nil }
        return controller
    }

    private func release() {
        let previousController = controller
        let previousMount = mountID
        mountID = nil
        if let previousMount {
            previousController?.detach(previousMount)
        }
    }

    private func refreshActivity() {
        guard let window, windowState.isVisible, !windowState.isOccluded else {
            setMode(.inactive)
            return
        }
        let nonactivating = (window as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
        let activeApp = windowState.isActiveApplication
        let nextMode: OverlayWindowMode =
            if windowState.isKey, nonactivating || activeApp {
                .withKeyboard
            } else if !window.canBecomeKey, nonactivating || (activeApp && scenePhase == .active) {
                window.ignoresMouseEvents ? .displayOnly : .withoutKeyboard
            } else {
                .inactive
            }
        setMode(nextMode)
    }

    private func setMode(_ nextMode: OverlayWindowMode) {
        guard mode != nextMode else { return }
        mode = nextMode
        if let mountID {
            controller?.setActive(nextMode != .inactive, clickThrough: nextMode == .displayOnly, mountID: mountID)
        }
    }
}

@MainActor
@Observable
private final class BoundItemSource<ID> {
    @ObservationIgnored private weak var controller: OverlayController?
    private var handle: OverlayHandle<Void>?
    private var waiterTask: Task<Void, Never>?
    private var currentKey: ID?
    private var isAppeared = false

    isolated deinit {
        waiterTask?.cancel()
        handle?.dismiss()
    }

    func setAppeared(_ appeared: Bool) {
        isAppeared = appeared
        if !appeared {
            teardown()
        }
    }

    func sync<Item: Sendable, Card: View>(
        item: Item?,
        key: ID?,
        controller: OverlayController?,
        descriptor: OverlayDescriptor<Void>,
        clearBinding: @escaping @MainActor () -> Void,
        @ContentBuilder build: @escaping @MainActor (Item) -> Card,
    ) where ID: Equatable {
        guard isAppeared, let controller, let item, let key else {
            teardown()
            return
        }
        if self.controller === controller, currentKey == key, let handle, handle.state.isLive || handle.state == .queued {
            return
        }
        let previous: OverlayHandle<Void>? =
            if self.controller === controller, let handle, handle.state.isLive || handle.state == .queued {
                handle
            } else {
                nil
            }
        waiterTask?.cancel()
        waiterTask = nil
        if previous == nil {
            handle?.dismiss()
        }
        self.controller = controller
        currentKey = key
        let nextHandle = controller.present(descriptor, replacing: previous) {
            build(item)
        }
        handle = nextHandle
        waiterTask = Task { @MainActor [weak self] in
            do throws(CancellationError) {
                let outcome = try await nextHandle.waitUntilFinished()
                guard !Task.isCancelled, let self, handle?.id == nextHandle.id else { return }
                handle = nil
                currentKey = nil
                if case .ended(let reason) = outcome, reason != .replaced, reason != .ownerReleased {
                    clearBinding()
                }
            } catch {
                return
            }
        }
    }

    private func teardown() {
        waiterTask?.cancel()
        waiterTask = nil
        currentKey = nil
        handle?.dismiss()
        handle = nil
        controller = nil
    }
}

@MainActor
@Observable
private final class TooltipPanelSession {
    @ObservationIgnored private var panel: SurfacePanel<TooltipPanelCard>?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private weak var anchorView: NSView?
    @ObservationIgnored private var anchorRect: CGRect = .zero

    isolated deinit {
        dismiss()
    }

    func updateAnchor(view: NSView, rect: CGRect, edge: PanelAnchorEdge) {
        anchorView = view
        anchorRect = rect
        guard let panel, panel.isPresented, !rect.isEmpty else { return }
        panel.updateFrame(at: .anchored(rect: rect, edge: edge))
    }

    func setAdmitted(
        _ admitted: Bool,
        text: LocalizedStringResource,
        shortcut: String?,
        edge: PanelAnchorEdge,
        clock: OverlayClock,
    ) {
        guard admitted else {
            dismiss()
            return
        }
        if let anchorView, let window = unsafe anchorView.window {
            let liveRect = window.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
            if !liveRect.isEmpty {
                anchorRect = liveRect
            }
        }
        let card = TooltipPanelCard(text: text, shortcut: shortcut)
        let activePanel = ensurePanel(initialCard: card)
        activePanel.updateContent(card)
        let placement: PanelPlacement = anchorRect.isEmpty ? .cursor() : .anchored(rect: anchorRect, edge: edge)
        activePanel.show(at: placement)
        startWatchdog(clock: clock)
    }

    func dismiss() {
        watchdogTask?.cancel()
        watchdogTask = nil
        panel?.dismiss(reason: .programmatic, animated: true)
    }

    private func ensurePanel(initialCard: TooltipPanelCard) -> SurfacePanel<TooltipPanelCard> {
        if let panel {
            return panel
        }
        let created = SurfacePanel(archetype: .tooltip) { initialCard }
        panel = created
        return created
    }

    private func startWatchdog(clock: OverlayClock) {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            do throws(CancellationError) {
                try await clock.sleep(for: tooltipWatchdogDuration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var overlayContext: OverlayPresentationContext?
    @Entry internal var overlayHostScopeActive = false
}

extension View {
    public func overlayHostScope() -> some View {
        environment(\.overlayHostScopeActive, true)
    }

    public func overlay<Card: View>(
        isPresented: Binding<Bool>,
        in controller: OverlayController? = nil,
        descriptor: OverlayDescriptor<Void> = OverlayDescriptor(lane: .sheet),
        @ContentBuilder content: @escaping @MainActor () -> Card,
    ) -> some View {
        let deduplicated = isPresented.removeDuplicates()
        return modifier(
            OverlayBindingModifier(
                item: deduplicated.wrappedValue ? true : nil,
                id: deduplicated.wrappedValue ? true : nil,
                controller: controller,
                descriptor: descriptor,
                clearBinding: { deduplicated.wrappedValue = false },
            ) { _ in content() }
        )
    }

    public func overlay<Item: Identifiable & Sendable, Card: View>(
        item: Binding<Item?>,
        in controller: OverlayController? = nil,
        descriptor: OverlayDescriptor<Void> = OverlayDescriptor(lane: .sheet),
        @ContentBuilder content: @escaping @MainActor (Item) -> Card,
    ) -> some View {
        let deduplicated = item.removeDuplicates { lhs, rhs in lhs?.id == rhs?.id }
        return modifier(
            OverlayBindingModifier(
                item: deduplicated.wrappedValue,
                id: deduplicated.wrappedValue?.id,
                controller: controller,
                descriptor: descriptor,
                clearBinding: { deduplicated.wrappedValue = nil },
                build: content,
            )
        )
    }

    public func surfaceTooltip(
        _ text: LocalizedStringResource,
        shortcut: String? = nil,
        placement: PanelAnchorEdge = .bottom,
        dwell: HoverDwell = .asymmetric,
        clock: OverlayClock = .continuous,
    ) -> some View {
        modifier(
            SurfaceTooltipModifier(
                text: text,
                shortcut: shortcut,
                placement: placement,
                dwell: dwell,
                clock: clock,
            )
        )
    }

    public func infoPopover<Details: View>(
        _ label: LocalizedStringResource? = nil,
        placement: Edge = .bottom,
        dwell: HoverDwell = .asymmetric,
        @ContentBuilder details: @escaping @MainActor () -> Details,
    ) -> some View {
        modifier(
            InfoPopoverModifier(
                label: label ?? LocalizedStringResource("More information", bundle: .module),
                placement: placement,
                dwell: dwell,
                details: details,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor
public struct OverlayCanvas<Content: View>: View {
    @Environment(\.overlayHostScopeActive) private var hasParentScope
    @State private var localController = OverlayController()
    private let controller: OverlayController?
    private let content: Content

    public init(controller: OverlayController? = nil, @ContentBuilder content: () -> Content) {
        self.controller = controller
        self.content = content()
    }

    public var body: some View {
        if hasParentScope, controller == nil {
            content
        } else {
            MountedOverlayCanvas(controller: controller ?? localController, content: content)
                .overlayHostScope()
        }
    }
}

private struct MountedOverlayCanvas<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.renderActivity) private var renderActivity
    @State private var session = OverlayHostSession()
    @State private var focusStack = FocusRestoreStack()
    @State private var disablesContent = false

    let controller: OverlayController
    let content: Content

    var body: some View {
        let mountID = session.mountID.flatMap { id in id == controller.mountID ? id : nil }
        let modalID = mountID.flatMap { _ in controller.isWindowActive ? controller.modalEntryID : nil }
        let hasModal = modalID != nil

        content
            .disabled(hasModal && disablesContent)
            .allowsHitTesting(!hasModal)
            .accessibilityHidden(hasModal)
            .overlay {
                if let mountID {
                    OverlayBandStack(
                        controller: controller,
                        mountID: mountID,
                        modalID: modalID,
                        focusMode: disablesContent ? session.mode : .inactive,
                        focusStack: focusStack,
                    )
                    .id(mountID)
                }
            }
            .environment(session.scopedController(controller))
            .onWindowEvent(
                onWindowChange: { window in
                    session.connectWindow(window)
                },
                { _, windowState in
                    session.updateWindowState(windowState)
                },
            )
            .onExitCommand(perform: escapeAction(mountID: mountID))
            .onChange(of: scenePhase, initial: true) { _, phase in
                session.setScenePhase(phase)
            }
            .onChange(of: renderActivity, initial: true) { _, activity in
                controller.setRenderActivity(activity)
            }
            .onChange(of: ObjectIdentifier(controller), initial: true) { _, _ in
                session.bind(controller)
            }
            .onChange(of: hasModal, initial: true) { _, activeModal in
                disablesContent = activeModal
            }
            .onAppear { session.setAppeared(true) }
            .onChange(of: controller.mountID) { _, current in
                if current == nil { session.claim() }
            }
            .onDisappear { session.setAppeared(false) }
    }

    private func escapeAction(mountID: UUID?) -> (() -> Void)? {
        guard session.mode == .withKeyboard,
            let mountID,
            let topID = controller.topEntryID,
            let entry = controller.entry(for: topID),
            entry.allowsInteractiveDismissal
        else { return nil }
        return {
            guard session.mode == .withKeyboard else { return }
            controller.handleEscape(mountID: mountID)
        }
    }
}

private struct OverlayBandStack: View {
    let controller: OverlayController
    let mountID: UUID
    let modalID: UUID?
    let focusMode: OverlayWindowMode
    let focusStack: FocusRestoreStack

    var body: some View {
        let backdrop = controller.backdropState
        ZStack {
            ForEach(OverlayBand.allCases, id: \.self) { band in
                if band == .backdrop {
                    OverlayBackdropHandoff(
                        controller: controller,
                        mountID: mountID,
                        owner: backdrop.owner,
                        disablesAnimations: backdrop.disablesAnimations,
                    )
                } else {
                    OverlayBandLayer(
                        controller: controller,
                        band: band,
                        mountID: mountID,
                        modalID: modalID,
                        focusMode: focusMode,
                        focusStack: focusStack,
                    )
                }
            }
        }
    }
}

private struct OverlayBackdropHandoff: View {
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy

    let controller: OverlayController
    let mountID: UUID
    let owner: OverlayEntry?
    let disablesAnimations: Bool

    var body: some View {
        let backdropConfig: (backdrop: OverlayBackdrop, dismissOnTap: Bool)? =
            if let owner, case .modal(let backdrop, let dismissOnBackdrop) = owner.interaction {
                (backdrop, dismissOnBackdrop)
            } else {
                nil
            }
        let resolvedAnimation =
            disablesAnimations
            ? nil
            : motionPolicy.resolve(backdropConfig?.backdrop.animation, fallback: backdropConfig?.backdrop.motionFallback ?? .fade)

        ZStack {
            if let config = backdropConfig?.backdrop {
                backdropFill(config)
                    .ignoresSafeArea()
                    .blendMode(.plusLighter)
                    .transition(.opacity)
                    .contentShape(.rect)
                    .onTapGesture {
                        guard backdropConfig?.dismissOnTap == true,
                            let owner,
                            controller.modalEntryID == owner.id
                        else { return }
                        controller.exit(owner, mountID: mountID, reason: .backdropTap)
                    }
                    .accessibilityHidden(true)
            }
        }
        .animation(resolvedAnimation, value: owner?.id)
        .transaction(value: owner?.id) { transaction in
            guard disablesAnimations || motionPolicy == .disabled else { return }
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    @ViewBuilder
    private func backdropFill(_ backdrop: OverlayBackdrop) -> some View {
        let base = Rectangle().fill(theme.colors[backdrop.role].opacity(backdrop.elevation.spec.opacity))
        if let material = backdrop.material {
            base.surface(material.surfaceTier, in: Rectangle())
        } else {
            base
        }
    }
}

private struct OverlayBandLayer: View {
    let controller: OverlayController
    let band: OverlayBand
    let mountID: UUID
    let modalID: UUID?
    let focusMode: OverlayWindowMode
    let focusStack: FocusRestoreStack

    var body: some View {
        let bandEntries = controller.entries(in: band)
        let groupedByPlacement = OrderedDictionary(grouping: bandEntries, by: \.entry.layout.placement)

        ZStack {
            ForEach(OverlayPlacement.allCases, id: \.self) { placement in
                if let items = groupedByPlacement[placement], !items.isEmpty {
                    OverlayGroupLayout(alignment: placement.alignment) {
                        ForEach(items, id: \.entry.id) { item in
                            OverlayCard(
                                controller: controller,
                                entry: item.entry,
                                slotID: item.slotID,
                                slotState: item.state,
                                mountID: mountID,
                                blocked: modalID != nil && modalID != item.entry.id,
                                focusMode: item.entry.interaction.isModal ? focusMode : .inactive,
                                focusStack: focusStack,
                            )
                        }
                    }
                }
            }
        }
    }
}

private struct OverlayCard: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @FocusState private var keyboardFocus: Bool
    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocus: Bool
    @State private var visibility = OverlayCardVisibility.hidden
    @State private var appearedID: UUID?
    @State private var footprint: CGSize?
    @State private var hovered = false

    let controller: OverlayController
    let entry: OverlayEntry
    let slotID: UUID
    let slotState: OverlaySlotEntry
    let mountID: UUID
    let blocked: Bool
    let focusMode: OverlayWindowMode
    let focusStack: FocusRestoreStack

    var body: some View {
        let isModal = entry.interaction.isModal
        let contentID = visibility.contentID
        let appearedContent = appearedID == contentID ? appearedID : nil
        let exposed = controller.isWindowActive && appearedContent != nil && slotState.phase.isLive && slotState.isInstalled && !blocked
        let interactive = exposed && entry.interaction.acceptsInput
        let activation = controller.activationID
        let focus: OverlayCardFocus? =
            if interactive, isModal, focusMode != .inactive, let activation {
                OverlayCardFocus(activation: activation, mode: focusMode)
            } else {
                nil
            }
        let completedEntrance: UUID? =
            if slotState.isInstalled, case .shown(let id) = visibility, appearedContent == id { id } else { nil }
        let phase: OverlayCardPhase =
            switch (slotState.phase, activation) {
                case (.presenting, let activation?): .entering(activation: activation, revision: slotState.refreshRevision)
                case (.presented, let activation?), (.awaitingCloseVeto, let activation?): .restoring(activation: activation, revision: slotState.refreshRevision)
                case (.dismissing, _): .leaving
                case (.queued, _), (.presenting, nil), (.presented, nil), (.awaitingCloseVeto, nil), (.finished, _): .waiting
            }
        let disablesAnimations =
            switch phase {
                case .entering: slotState.entranceDisablesAnimations
                case .leaving: slotState.exitDisablesAnimations
                case .waiting, .restoring: true
            }
        let animated = motionPolicy.permitsCrossfade && !disablesAnimations
        let transitionPolicy: MotionPolicy = animated ? motionPolicy : .disabled

        ZStack {
            if let contentID {
                cardContent(isModal: isModal, interactive: interactive)
                    .environment(\.overlayContext, entry.context)
                    .environment(controller)
                    .onAppear {
                        guard visibility.contentID == contentID else { return }
                        appearedID = contentID
                        controller.install(entry, mountID: mountID)
                    }
                    .onDisappear {
                        if appearedID == contentID { appearedID = nil }
                    }
                    .onAdmittedHover { hovered = $0 }
                    .onGeometryChange(for: CGSize.self) { proxy in
                        OverlayCanvasClip.clamp(proxy.size)
                    } action: { size in
                        footprint = size
                    }
                    .id(contentID)
                    .transition(entry.transition.policyTransition(policy: transitionPolicy))
            }
        }
        .frame(
            minWidth: contentID == nil ? footprint?.width : nil,
            maxWidth: entry.layout.maxWidth ?? OverlayCanvasClip.maximumExtent,
            minHeight: contentID == nil ? footprint?.height : nil,
            maxHeight: entry.layout.maxHeight ?? OverlayCanvasClip.maximumExtent,
        )
        .disabled(!interactive)
        .allowsHitTesting(interactive)
        .accessibilityHidden(!exposed)
        .onChange(of: phase, initial: true) { _, nextPhase in
            let animation = animated ? MotionScale.standard.animation(for: .snappy, policy: motionPolicy) : nil
            var transaction = Transaction(animation: animation)
            transaction.disablesAnimations = disablesAnimations || motionPolicy == .disabled
            let nextVisibility: OverlayCardVisibility
            switch nextPhase {
                case .waiting:
                    guard !slotState.isInstalled, visibility != .hidden else { return }
                    nextVisibility = .hidden
                case .entering, .restoring:
                    if let id = visibility.contentID {
                        if appearedID == id { controller.install(entry, mountID: mountID) }
                        return
                    }
                    guard controller.prepare(entry, mountID: mountID) else { return }
                    let id = UUID()
                    if case .entering = nextPhase {
                        nextVisibility = .entering(id)
                        transaction.addAnimationCompletion(criteria: .removed) {
                            if visibility == .entering(id) { visibility = .shown(id) }
                        }
                    } else {
                        nextVisibility = .shown(id)
                    }
                case .leaving:
                    nextVisibility = .hidden
                    transaction.addAnimationCompletion(criteria: .removed) {
                        controller.didRemove(entry, mountID: mountID)
                    }
            }
            withTransaction(transaction) { visibility = nextVisibility }
        }
        .onChange(of: completedEntrance) { _, id in
            if let id, appearedID == id, visibility == .shown(id) {
                controller.didPresent(entry, mountID: mountID)
            }
        }
        .onChange(of: interactive && hovered ? activation : nil) { _, active in
            controller.hover(active != nil, over: entry, mountID: mountID)
        }
        .onChange(of: focus) { previous, current in
            guard let current,
                slotState.isInstalled,
                let appearedID,
                visibility.contentID == appearedID,
                controller.mountID == mountID,
                controller.activationID == current.activation,
                controller.isWindowActive,
                controller.modalEntryID == entry.id,
                slotState.phase.isLive
            else {
                keyboardFocus = false
                accessibilityFocus = false
                return
            }
            if previous?.activation != current.activation {
                accessibilityFocus = true
            }
            keyboardFocus = current.mode == .withKeyboard
        }
        .onChange(of: keyboardFocus) { wasFocused, isFocused in
            if wasFocused, !isFocused, entry.context.isEscapeArmed {
                entry.context.disarmEscape()
            }
        }
        .layoutValue(key: OverlayCardPosition.self, value: OverlayCardPosition(id: entry.id, slot: slotID, isDeparting: phase == .leaving))
    }

    @ViewBuilder
    private func cardContent(isModal: Bool, interactive: Bool) -> some View {
        entry.renderedContent
            .overlay(alignment: .bottom) {
                if entry.context.isEscapeArmed {
                    Text("Press Escape again to dismiss", bundle: .module)
                        .font(.caption)
                        .padding(.horizontal, theme.spacing.sm)
                        .padding(.vertical, theme.spacing.xs)
                        .surface(.panel, in: Capsule())
                        .padding(.bottom, theme.spacing.sm)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .modifier(
                OverlayCardGestureModifier(gesture: entry.gesture, isEnabled: interactive && entry.allowsInteractiveDismissal) {
                    controller.exit(entry, mountID: mountID, reason: .gesture)
                }
            )
            .background {
                if isModal {
                    Color.clear
                        .contentShape(.rect)
                        .onTapGesture {}
                        .accessibilityHidden(true)
                }
            }
            .focusTrap(
                isActive: isModal && interactive && focusMode == .withKeyboard,
                restoresFocus: isModal,
                restoreStack: focusStack,
            )
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(isModal ? .isModal : [])
            .accessibilityFocused($accessibilityFocus)
            .focusable(isModal && interactive && focusMode == .withKeyboard)
            .focused($keyboardFocus)
            .accessibilityAction(.escape) {
                guard entry.interaction.acceptsInput, entry.allowsInteractiveDismissal else { return }
                if controller.topEntryID == entry.id {
                    controller.handleEscape(mountID: mountID)
                } else {
                    controller.exit(entry, mountID: mountID, reason: .escape)
                }
            }
    }
}

private struct OverlayCardGestureModifier: ViewModifier {
    let gesture: OverlayGesture?
    let isEnabled: Bool
    let onDismiss: @MainActor () -> Void

    @State private var wheelSequence = WheelSequence<CGFloat>.idle
    @State private var wheelAccumulated: CGFloat = 0

    func body(content: Content) -> some View {
        switch gesture {
            case .dragDismiss(let drag):
                content.pointerDrag(drag.configuration, isEnabled: isEnabled) { transition in
                    guard transition.phase == .ended,
                        let sample = transition.sample,
                        drag.shouldDismiss(for: sample.translation)
                    else { return }
                    onDismiss()
                }
            case .wheelDismiss(let wheel):
                content
                    .onWheelScroll { event in
                        guard isEnabled,
                            let sample = WheelSample(event, axis: wheel.axis),
                            let result = wheel.evaluating(
                                sample: sample,
                                sequence: wheelSequence,
                                accumulated: wheelAccumulated,
                            )
                        else { return false }
                        wheelSequence = result.sequence
                        wheelAccumulated = result.accumulated
                        if result.shouldDismiss {
                            onDismiss()
                        }
                        return result.consumed
                    }
                    .onChange(of: isEnabled) { _, enabled in
                        if !enabled {
                            wheelSequence = .idle
                            wheelAccumulated = 0
                        }
                    }
                    .onDisappear {
                        wheelSequence = .idle
                        wheelAccumulated = 0
                    }
            case nil:
                content
        }
    }
}

private struct OverlayGroupLayout: Layout {
    // --- [TYPES]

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
            maxima = maxima.map { current in (max(current.before, guide), max(current.after, remainder)) } ?? (guide, remainder)
        }
    }

    // --- [LAYOUT]

    let alignment: Alignment

    func makeCache(subviews _: Subviews) -> [UUID: Placement] { [:] }

    func updateCache(_ cache: inout [UUID: Placement], subviews: Subviews) {
        let retained = Set(subviews.compactMap { view in view[OverlayCardPosition.self]?.id })
        cache = cache.filter { pair in retained.contains(pair.key) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout [UUID: Placement]) -> CGSize {
        CGSize(
            width: OverlayCanvasClip.clamp(proposal.width),
            height: OverlayCanvasClip.clamp(proposal.height),
        )
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout [UUID: Placement]) {
        let cards: [Card] = subviews.compactMap { view in
            view[OverlayCardPosition.self].map { position in (view, position) }
        }
        let active = cards.filter { card in !card.position.isDeparting || cache[card.position.id] == nil }
        let grouped = OrderedDictionary(grouping: active, by: \.position.slot).values
        let minimum = ProposedViewSize(width: bounds.width, height: 0)
        let maximum = ProposedViewSize(bounds.size)
        let rows = grouped.map { rowCards in
            let spacing = rowCards.reduce(into: ViewSpacing.zero) { accumulated, card in
                accumulated.formUnion(card.view.spacing)
            }
            guard grouped.count > 1 else {
                return Row(cards: rowCards, spacing: spacing, flexibility: 0)
            }
            let minHeight = rowCards.lazy.map { card in card.view.sizeThatFits(minimum).height }.max() ?? 0
            let maxHeight = rowCards.lazy.map { card in card.view.sizeThatFits(maximum).height }.max() ?? 0
            return Row(cards: rowCards, spacing: spacing, flexibility: maxHeight - minHeight)
        }
        let gaps = zip(rows, rows.dropFirst()).map { pair in
            pair.0.spacing.distance(to: pair.1.spacing, along: .vertical)
        }
        let totalSpacing = gaps.reduce(CGFloat.zero, +)
        let measured = measure(rows, in: bounds.width, height: max(0, bounds.height - totalSpacing))
        cachePlacements(measured, gaps: gaps, in: bounds.size, cache: &cache)

        for card in cards {
            guard let placement = cache[card.position.id] else { continue }
            let origin = CGPoint(x: bounds.minX + placement.frame.minX, y: bounds.minY + placement.frame.minY)
            card.view.place(at: origin, anchor: .topLeading, proposal: placement.proposal)
        }
    }

    private func measure(_ rows: [Row], in width: CGFloat, height: CGFloat) -> [MeasuredRow] {
        let indices = rows.indices.sorted { lhs, rhs in rows[lhs].flexibility < rows[rhs].flexibility }
        var remaining = height
        var measured = [MeasuredRow?](repeating: nil, count: rows.count)
        let guide = alignment.vertical
        for (offset, index) in indices.enumerated() {
            let proposal = ProposedViewSize(width: width, height: max(0, remaining) / CGFloat(rows.count - offset))
            let cards: [MeasuredCard] = rows[index].cards.map { card in
                (card.position.id, card.view.dimensions(in: proposal))
            }
            let extents = cards.reduce(into: AlignmentExtents()) { extents, card in
                extents.include(card.dimensions[guide], in: card.dimensions.height)
            }
            let row = MeasuredRow(cards: cards, proposal: proposal, above: extents.before, below: extents.after)
            measured[index] = row
            remaining -= row.height
        }
        return measured.compactMap(\.self)
    }

    private func cachePlacements(_ rows: [MeasuredRow], gaps: [CGFloat], in size: CGSize, cache: inout [UUID: Placement]) {
        let horizontal = alignment.horizontal
        let vertical = alignment.vertical
        let extents = rows.lazy.flatMap(\.cards).reduce(into: AlignmentExtents()) { accumulated, card in
            accumulated.include(card.dimensions[horizontal], in: card.dimensions.width)
        }
        let rowHeights: CGFloat = rows.reduce(0) { total, row in total + row.height }
        let totalHeight: CGFloat = rowHeights + gaps.reduce(0) { total, gap in total + gap }
        let xFraction: CGFloat =
            switch horizontal {
                case .leading: 0
                case .trailing: 1
                default: 0.5
            }
        let yFraction: CGFloat =
            switch vertical {
                case .top: 0
                case .bottom: 1
                default: 0.5
            }
        let alignedX = (size.width - extents.before - extents.after) * xFraction + extents.before
        var top = (size.height - totalHeight) * yFraction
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

private struct OverlayBindingModifier<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    @Environment(OverlayController.self) private var scopedController: OverlayController?
    @State private var source = BoundItemSource<ID>()
    let item: Item?
    let id: ID?
    let controller: OverlayController?
    let descriptor: OverlayDescriptor<Void>
    let clearBinding: @MainActor () -> Void
    let build: @MainActor (Item) -> Card

    func body(content: Content) -> some View {
        let activeController = controller ?? scopedController
        let controllerKey = activeController.map(ObjectIdentifier.init)
        content
            .onAppear {
                source.setAppeared(true)
                sync(with: activeController)
            }
            .onChange(of: id) { _, _ in
                sync(with: activeController)
            }
            .onChange(of: controllerKey) { _, _ in
                sync(with: activeController)
            }
            .onDisappear {
                source.setAppeared(false)
            }
    }

    private func sync(with activeController: OverlayController?) {
        source.sync(
            item: item,
            key: id,
            controller: activeController,
            descriptor: descriptor,
            clearBinding: clearBinding,
            build: build,
        )
    }
}

private struct TooltipPanelCard: View {
    @Environment(\.theme) private var theme
    let text: LocalizedStringResource
    let shortcut: String?

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            Text(text)
                .font(.callout)
            if let shortcut, !shortcut.isEmpty {
                Text(shortcut)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, theme.spacing.sm)
                    .padding(.vertical, theme.spacing.xxs)
                    .surface(.selection(strength: .highlight), in: RoundedRectangle(cornerRadius: theme.radii.control))
            }
        }
        .padding(.horizontal, theme.spacing.md)
        .padding(.vertical, theme.spacing.sm)
        .surface(.panel, in: RoundedRectangle(cornerRadius: theme.radii.card))
    }
}

private struct TooltipAnchorProbe: NSViewRepresentable {
    let onFrameChange: @MainActor (NSView, CGRect) -> Void

    func makeNSView(context _: Context) -> ProbeView {
        ProbeView(onFrameChange: onFrameChange)
    }

    func updateNSView(_ view: ProbeView, context _: Context) {
        view.onFrameChange = onFrameChange
        view.reportFrame()
    }

    final class ProbeView: NSView {
        var onFrameChange: @MainActor (NSView, CGRect) -> Void
        private var lastReported: CGRect = .zero

        init(onFrameChange: @escaping @MainActor (NSView, CGRect) -> Void) {
            self.onFrameChange = onFrameChange
            super.init(frame: .zero)
            isHidden = true
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override func layout() {
            super.layout()
            reportFrame()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportFrame()
        }

        func reportFrame() {
            guard let window = unsafe self.window else { return }
            let screenRect = window.convertToScreen(convert(bounds, to: nil))
            guard screenRect != lastReported else { return }
            lastReported = screenRect
            onFrameChange(self, screenRect)
        }
    }
}

private struct SurfaceTooltipModifier: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.renderActivity) private var renderActivity
    @State private var session = TooltipPanelSession()

    let text: LocalizedStringResource
    let shortcut: String?
    let placement: PanelAnchorEdge
    let dwell: HoverDwell
    let clock: OverlayClock

    func body(content: Content) -> some View {
        let canShow = isEnabled && !renderActivity.isPaused
        content
            .background {
                TooltipAnchorProbe { view, rect in
                    session.updateAnchor(view: view, rect: rect, edge: placement)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .onAdmittedHover(dwell: dwell) { admitted in
                session.setAdmitted(
                    admitted && canShow,
                    text: text,
                    shortcut: shortcut,
                    edge: placement,
                    clock: clock,
                )
            }
            .onChange(of: canShow) { _, allowed in
                if !allowed { session.dismiss() }
            }
            .onDisappear { session.dismiss() }
    }
}

private struct InfoPopoverModifier<Details: View>: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.theme) private var theme
    @State private var isHovered = false
    @State private var isExpanded = false

    let label: LocalizedStringResource
    let placement: Edge
    let dwell: HoverDwell
    let details: @MainActor () -> Details

    func body(content: Content) -> some View {
        let presented = Binding(
            get: { isEnabled && (isExpanded || (isHovered && appearsActive)) },
            set: { next in
                if !next {
                    isExpanded = false
                    isHovered = false
                }
            },
        )
        HStack(spacing: theme.spacing.sm) {
            content
            Button {
                isExpanded.toggle()
            } label: {
                Label {
                    Text(label)
                } icon: {
                    Image(systemName: "info.circle")
                }
                .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .onAdmittedHover(dwell: dwell) { admitted in
                isHovered = admitted
            }
            .popover(isPresented: presented, arrowEdge: placement) {
                details()
                    .padding()
                    .allowsHitTesting(isExpanded)
                    .accessibilityHidden(!isExpanded)
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                isExpanded = false
                isHovered = false
            }
        }
        .onDisappear {
            isExpanded = false
            isHovered = false
        }
    }
}
