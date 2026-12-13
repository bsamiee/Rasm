internal import Algorithms
internal import AppKit
public import CasePaths
public import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum OverlayWindowMode: Equatable {
    case inactive
    case displayOnly
    case withoutKeyboard
    case withKeyboard
}

private enum OverlayCardPhase: Equatable {
    case waiting
    case entering(activation: UInt64)
    case restoring(activation: UInt64)
    case leaving
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let tooltipWatchdogDuration: Duration = .seconds(10)

// --- [MODELS] --------------------------------------------------------------------------

private struct OverlayCardFocus: Equatable {
    let activation: UInt64
    let mode: OverlayWindowMode
}

private struct OverlayCardPresentation {
    let id = UUID()
    var isSettled: Bool
    var hasAppeared = false
    var isHovered = false

    var isReady: Bool { hasAppeared && isSettled }
}

private struct OverlayCardPosition: LayoutValueKey {
    static let defaultValue: Self? = nil

    let id: UUID
    let slot: UUID
    let band: OverlayBand
    let placement: OverlayPlacement
    let isDeparting: Bool
}

private struct OverlayBackdropPaint: Hashable {
    let elevation: Elevation.Level
    let role: Palette.Role
    let material: OverlayMaterialPreset?

    init(_ backdrop: OverlayBackdrop) {
        elevation = backdrop.elevation
        role = backdrop.role
        material = backdrop.material
    }
}

private struct OverlayBindingIntent<ID: Equatable>: Equatable {
    let id: ID?
    let controller: ObjectIdentifier?
    let parent: UUID?
}

public struct OverlayCanvasClip: Sendable {
    public static let maximumExtent: CGFloat = 65_536

    public static func clamp(_ size: CGSize) -> CGSize { CGSize(width: size.width.isFinite ? clamp(size.width) : maximumExtent, height: size.height.isFinite ? clamp(size.height) : maximumExtent) }

    public static func clamp(_ value: CGFloat?) -> CGFloat {
        switch value {
        case let value? where value.isFinite: min(max(value, 0), maximumExtent)
        default: 0
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class OwnedWindowOverlays {
    let controller = OverlayController()

    isolated deinit { controller.invalidate() }
}

@MainActor final class OverlayEntry: Identifiable {
    let layout: OverlayLayout
    let transition: OverlayReplacementTransition
    let interaction: OverlayInteraction
    let gesture: OverlayGesture?
    let context: OverlayPresentationContext
    let closeVeto: (@MainActor @Sendable (OverlayCloseReason) async -> OverlayCloseDecision)?
    private let contentStorage: @MainActor () -> AnyView

    init<Output, Content: View>(_ descriptor: OverlayDescriptor<Output>, context: OverlayPresentationContext, content: @escaping @MainActor () -> Content) {
        self.layout = descriptor.layout
        self.transition = descriptor.transition
        self.interaction = descriptor.interaction
        self.gesture = descriptor.gesture
        self.context = context
        self.closeVeto = descriptor.closeVeto
        self.contentStorage = { AnyView(content()) }
    }

    nonisolated var id: UUID { context.id }
    var lane: OverlayLane { context.lane }
    var allowsInteractiveDismissal: Bool { context.allowsInteractiveDismissal }
    var renderedContent: some View { contentStorage() }
}

@MainActor @Observable private final class OverlayHostSession {
    @ObservationIgnored private weak var controller: OverlayController?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var appeared = false
    @ObservationIgnored private var scenePhase = ScenePhase.inactive
    @ObservationIgnored private var windowState = WindowState.detached
    @ObservationIgnored private var inheritedActivity = RenderActivity.active

    private(set) var mountID: UUID?
    private(set) var mode = OverlayWindowMode.inactive
    private(set) var activity = RenderActivity.active
    private(set) var focusTracker: FocusModalityTracker?
    let commands = CommandCenter()
    let triggers = ActionTriggerCenter()
    let scope = WindowScope()

    isolated deinit { release() }

    func bind(_ controller: OverlayController) {
        switch self.controller {
        case let current? where current === controller: break
        default:
            release()
            self.controller = controller
            claim()
        }
    }

    func appear(activity: RenderActivity) {
        setInheritedActivity(activity)
        appeared = true
        claim()
    }

    func disappear() {
        appeared = false
        release()
    }

    func setScenePhase(_ phase: ScenePhase) {
        scenePhase = phase
        refreshActivity()
    }

    func setInheritedActivity(_ activity: RenderActivity) {
        inheritedActivity = activity
        refreshActivity()
    }

    func connectWindow(_ window: NSWindow?) {
        switch self.window {
        case let current where current === window: break
        default: release()
        }
        self.window = window
        focusTracker = window.map(FocusModalityTracker.for)
        self.windowState = window.map { target in WindowObserver.existing(for: target)?.state ?? WindowState(window: target) } ?? .detached
        refreshActivity()
        claim()
    }

    func updateWindowState(_ state: WindowState) {
        windowState = state
        refreshActivity()
        claim()
    }

    func claim() {
        switch (controller, appeared && window != nil && mountID == nil) {
        case (let controller?, true) where controller.canAttach:
            let id = UUID()
            mountID = id
            controller.windowScope = scope
            controller.hostWindow = window
            controller.attach(id, active: mode != .inactive, clickThrough: mode == .displayOnly, activity: activity)
        default: break
        }
    }

    func scopedController(_ controller: OverlayController) -> OverlayController? { self.controller === controller && mountID != nil && controller.mountID == mountID ? controller : nil }

    private func release() {
        switch (controller, mountID.take()) {
        case let (controller?, id?) where controller.mountID == id:
            controller.windowScope = nil
            controller.hostWindow = nil
            controller.detach(id)
        default: break
        }
    }

    private func refreshActivity() {
        let isVisible = windowState.isVisible && !windowState.isOccluded
        let nextActivity = inheritedActivity.merged(with: window == nil || isVisible ? .active : .paused)
        let nextMode =
            (isVisible ? window : nil).map { window -> OverlayWindowMode in
                let nonactivating = (window as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
                let activeApp = windowState.isActiveApplication
                return switch (windowState.isKey && (nonactivating || activeApp), nonactivating || (activeApp && scenePhase == .active && !window.canBecomeKey)) {
                case (true, _): .withKeyboard
                case (false, true): window.ignoresMouseEvents ? .displayOnly : .withoutKeyboard
                case (false, false): .inactive
                }
            } ?? .inactive
        let changed = mode != nextMode || activity != nextActivity
        mode = nextMode
        activity = nextActivity
        switch (controller, mountID) {
        case let (controller?, id?) where changed: controller.setActive(nextMode != .inactive, clickThrough: nextMode == .displayOnly, mountID: id, activity: nextActivity)
        default: break
        }
    }
}

@MainActor private final class BoundItemSource {
    private weak var controller: OverlayController?
    private var handle: OverlayHandle<Void>?
    private var waiterTask: Task<Void, Never>?
    private var currentParent: UUID?

    isolated deinit { withdraw() }

    func submit<Card: View>(
        controller: OverlayController, parentID: UUID?, disablesAnimations: Bool, descriptor: OverlayDescriptor<Void>, clearBinding: @escaping @MainActor () -> Void,
        @ContentBuilder build: @escaping @MainActor () -> Card
    ) {
        waiterTask.take()?.cancel()
        let previous: OverlayHandle<Void>?
        switch (self.controller, handle) {
        case let (current?, handle?) where current === controller && currentParent == parentID && (handle.state.isLive || handle.state == .queued): previous = handle
        default:
            withdraw()
            previous = nil
        }
        self.controller = controller
        currentParent = parentID
        let next = controller.present(descriptor, replacing: previous, parentID: parentID, disablesAnimations: disablesAnimations, content: build)
        handle = next
        waiterTask = Task { @MainActor [weak self] in
            do throws(CancellationError) {
                switch (try await next.waitUntilFinished(), self) {
                case (.ended(let reason), let source?) where !Task.isCancelled && source.handle?.id == next.id:
                    source.handle = nil
                    source.waiterTask = nil
                    switch reason {
                    case .replaced, .ownerReleased: break
                    default: clearBinding()
                    }
                default: break
                }
            } catch {}
        }
    }

    func withdraw(disablesAnimations: Bool = true) {
        waiterTask.take()?.cancel()
        let owner = controller
        currentParent = nil
        controller = nil
        switch handle.take() {
        case let previous?: owner?.cancel(id: previous.id, disablesAnimations: disablesAnimations)
        case nil: break
        }
    }
}

@MainActor private final class TooltipPanelSession {
    private var handle: OverlayHandle<Void>?
    private weak var overlayController: OverlayController?
    private var panel: SurfacePanel<TooltipPanelCard>?
    private var watchdogTask: Task<Void, Never>?
    private weak var anchorView: NSView?

    isolated deinit { dismiss() }

    func updateAnchor(view: NSView, rect: CGRect, edge: Edge) {
        anchorView = view
        let placement = rect.isEmpty ? nil : PanelPlacement.anchored(rect: rect, edge: edge)
        switch placement {
        case let placement?:
            switch handle {
            case let handle?: overlayController?.repositionPanel(id: handle.id, at: placement)
            case nil: break
            }
            (panel?.isPresented == true ? panel : nil)?.updateFrame(at: placement)
        case nil: dismiss()
        }
    }

    func present(controller: OverlayController?, scope: WindowScope?, text: LocalizedStringResource, shortcut: String?, edge: Edge, theme: Theme, clock: OverlayClock) {
        dismiss()
        let anchor = anchorView.flatMap { view in unsafe view.window?.convertToScreen(view.convert(view.bounds, to: nil)) }
        let placement = anchor.flatMap { rect in rect.isEmpty ? nil : PanelPlacement.anchored(rect: rect, edge: edge) } ?? .cursor()
        let card = TooltipPanelCard(text: text, shortcut: shortcut, fallbackTheme: scope == nil ? theme : nil)
        switch controller {
        case let controller?:
            overlayController = controller
            handle = controller.present(OverlayDescriptor(lane: .tooltip, backend: .panel(.tooltip, placement: placement), timeout: tooltipWatchdogDuration)) { card }
        case nil:
            let activePanel = panel ?? SurfacePanel(profile: .tooltip) { card }
            activePanel.inheritedScope = scope
            panel = activePanel
            activePanel.updateContent(card)
            activePanel.show(at: placement)
            watchdogTask = Task { @MainActor [weak self] in
                do throws(CancellationError) {
                    try await clock.sleep(for: tooltipWatchdogDuration)
                    switch self {
                    case let owner? where !Task.isCancelled: owner.dismiss()
                    default: break
                    }
                } catch {}
            }
        }
    }

    func dismiss() {
        handle.take()?.dismiss()
        overlayController = nil
        watchdogTask.take()?.cancel()
        panel?.dismiss(reason: .programmatic, animated: true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var overlayContext: OverlayPresentationContext?
    @Entry fileprivate var overlayFocusStack: FocusRestoreStack?
}

extension View {
    public func overlay<Card: View>(
        isPresented: Binding<Bool>, in controller: OverlayController? = nil, descriptor: OverlayDescriptor<Void> = OverlayDescriptor(lane: .sheet),
        @ContentBuilder content: @escaping @MainActor () -> Card
    ) -> some View {
        let presented = isPresented.wrappedValue
        return modifier(
            OverlayBindingModifier(
                id: presented ? true : nil, controller: controller, disablesAnimations: isPresented.transaction.disablesAnimations, descriptor: descriptor, identify: { $0 },
                read: { isPresented.wrappedValue ? true : nil }, clear: { isPresented.wrappedValue = false }
            ) { _ in content() })
    }

    public func overlay<Item: Identifiable & Sendable, Card: View>(
        item: Binding<Item?>, in controller: OverlayController? = nil, descriptor: OverlayDescriptor<Void> = OverlayDescriptor(lane: .sheet),
        @ContentBuilder content: @escaping @MainActor (Item) -> Card
    ) -> some View {
        modifier(
            OverlayBindingModifier(
                id: item.wrappedValue?.id, controller: controller, disablesAnimations: item.transaction.disablesAnimations, descriptor: descriptor, identify: \.id, read: { item.wrappedValue },
                clear: { item.wrappedValue = nil }, build: content))
    }

    public func overlay<Enum: Sendable, Case: Identifiable & Sendable, Card: View>(
        item: Binding<Enum?>, case casePath: CaseKeyPath<Enum, Case>, in controller: OverlayController? = nil, descriptor: OverlayDescriptor<Void> = OverlayDescriptor(lane: .sheet),
        @ContentBuilder content: @escaping @MainActor (Case) -> Card
    ) -> some View {
        let path = AnyCasePath(casePath)
        return overlay(
            item: Binding(
                get: { item.wrappedValue.flatMap(path.extract(from:)) },
                set: { value in
                    switch value {
                    case let unwrapped?: item.wrappedValue = path.embed(unwrapped)
                    case nil where item.wrappedValue.flatMap(path.extract(from:)) != nil: item.wrappedValue = nil
                    case nil: break
                    }
                }
            ).transaction(item.transaction), in: controller, descriptor: descriptor, content: content)
    }

    public func surfaceTooltip(_ text: LocalizedStringResource, shortcut: String? = nil, placement: Edge = .bottom, dwell: HoverDwell = .asymmetric, clock: OverlayClock = .continuous) -> some View {
        modifier(SurfaceTooltipModifier(text: text, shortcut: shortcut, placement: placement, dwell: dwell, clock: clock))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public struct WindowRoot<Content: View>: View {
    @Environment(\.overlayFocusStack) private var parentScope
    private let controller: OverlayController?
    private let content: Content

    public init(overlays: OverlayController? = nil, @ContentBuilder content: () -> Content) {
        self.controller = overlays
        self.content = content()
    }

    public var body: some View {
        switch (controller, parentScope) {
        case (let controller?, _): MountedOverlayCanvas(controller: controller, content: content)
        case (nil, .some): content
        case (nil, nil): OwnedOverlayCanvas(content: content)
        }
    }
}

private struct OwnedOverlayCanvas<Content: View>: View {
    @State private var owner = OwnedWindowOverlays()
    let content: Content

    var body: some View { MountedOverlayCanvas(controller: owner.controller, content: content) }
}

private struct MountedOverlayCanvas<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.commandCenter) private var inheritedCommands
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.overlayContext) private var parentContext
    @Environment(\.actionTriggerCenter) private var inheritedTriggers
    @Environment(\.overlayFocusStack) private var inheritedFocusStack
    @Environment(\.windowInputTracker) private var inheritedInputTracker
    @State private var session = OverlayHostSession()
    @State private var localFocusStack = FocusRestoreStack()

    let controller: OverlayController
    let content: Content

    var body: some View {
        let scopedController = session.scopedController(controller)
        let mountID = scopedController?.mountID
        let modalID = mountID.flatMap { _ in controller.isWindowActive ? controller.modalEntryID : nil }
        let hasModal = modalID != nil
        let tracker = session.focusTracker
        let sameWindow = tracker != nil && tracker === inheritedInputTracker
        let focusStack = session.commands.windowFocusStack ?? (sameWindow ? inheritedFocusStack : nil) ?? localFocusStack
        let triggerOverride = inheritedInputTracker == nil || sameWindow ? inheritedTriggers : nil
        let triggers = triggerOverride ?? session.commands.windowActionTriggers ?? session.triggers
        let focusMode = hasModal && isEnabled && session.commands.ownsWindowInput ? session.mode : .inactive
        let admission: WindowCommandAdmission =
            switch (mountID, commandScopeDepth, session.mode) {
            case (.some, .some, .withKeyboard) where isEnabled: .keyboard
            case (.some, .some, .withoutKeyboard) where isEnabled: .pointer
            default: .inactive
            }

        let canvas = content.disabled(hasModal).suppressesPointerHover(hasModal).allowsHitTesting(!hasModal).accessibilityHidden(hasModal).overlay {
            switch mountID {
            case let mountID?: OverlayBandStack(controller: controller, mountID: mountID, modalID: modalID, focusMode: focusMode, focusStack: focusStack).id(mountID)
            case nil: EmptyView()
            }
        }
        return canvas.windowCommandScope(session.commands, admission: admission, parent: inheritedCommands, context: parentContext).commandPalette(using: scopedController, commands: session.commands)
            .environment(scopedController).environment(\.actionTriggerCenter, triggers)
            .environment(\.overlayFocusStack, focusStack).environment(\.windowFocusModality, tracker?.modality ?? .pointer).environment(\.windowInputTracker, tracker)
            .environment(\.renderActivity, session.activity).captureWindowScope(session.scope).observingSystemColors().onWindowEvent(
                onWindowChange: { window in session.connectWindow(window) }, { event, windowState in
                    switch event {
                    case .willClose: session.connectWindow(nil)
                    default: session.updateWindowState(windowState)
                    }
                }
            ).onExitCommand(perform: isEnabled ? escapeAction(mountID: mountID) : nil).onChange(of: scenePhase, initial: true) { _, phase in session.setScenePhase(phase) }.onChange(of: renderActivity) {
                _, activity in
                session.setInheritedActivity(activity)
            }.onChange(of: ObjectIdentifier(controller), initial: true) { _, _ in session.bind(controller) }.onAppear { session.appear(activity: renderActivity) }.onChange(of: controller.mountID) {
                _, _ in session.claim()
            }.onDisappear { session.disappear() }
    }

    private func escapeAction(mountID: UUID?) -> (() -> Void)? {
        switch (session.mode, mountID) {
        case (.withKeyboard, let mountID?) where session.commands.ownsWindowInput && controller.consumesEscape:
            {
                switch session.mode {
                case .withKeyboard where session.commands.ownsWindowInput: controller.handleEscape(mountID: mountID)
                default: break
                }
            }
        default: nil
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
        OverlayGroupLayout {
            OverlayBackdropHandoff(controller: controller, mountID: mountID, owner: backdrop.owner, modalID: modalID, disablesAnimations: backdrop.disablesAnimations).zIndex(
                Double(OverlayBand.backdrop.rawValue) - 0.5)
            ForEach(OverlayBand.allCases, id: \.self) { band in OverlayBandLayer(controller: controller, band: band, mountID: mountID, modalID: modalID, focusMode: focusMode, focusStack: focusStack) }
        }
    }
}

private struct OverlayBackdropHandoff: View {
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var paintedOwner: OverlayEntry?

    let controller: OverlayController
    let mountID: UUID
    let owner: OverlayEntry?
    let modalID: UUID?
    let disablesAnimations: Bool

    var body: some View {
        let hitOwner = owner.flatMap { candidate in candidate.id == modalID ? candidate : nil }
        ZStack {
            switch paintedOwner?.interaction {
            case .modal(let backdrop, _):
                let paint = OverlayBackdropPaint(backdrop)
                backdropFill(paint).opacity(paintedOwner?.context.backdropProgress ?? 1).ignoresSafeArea().id(paint).transition(.opacity).allowsHitTesting(false).accessibilityHidden(true)
            case .nonmodal, .passive, nil: EmptyView()
            }
            Color.clear.ignoresSafeArea().contentShape(.rect).onTapGesture {
                switch (hitOwner, hitOwner?.interaction) {
                case (let target?, .modal(_, true)) where controller.modalEntryID == target.id: controller.exit(target, mountID: mountID, reason: .backdropTap)
                default: break
                }
            }.allowsHitTesting(hitOwner != nil).accessibilityHidden(true)
        }.onChange(of: owner?.id, initial: true) { _, _ in
            let style: OverlayBackdrop? =
                switch (owner ?? paintedOwner)?.interaction {
                case .modal(let backdrop, _): backdrop
                case .nonmodal, .passive, nil: nil
                }
            let animation =
                disablesAnimations
                ? nil : motionPolicy.resolve(style?.animation.resolve(using: theme.motion), fallback: style?.motionFallback ?? .fade, reducedAnimation: theme.motion.reducedCrossfadeAnimation)
            var transaction = Transaction(animation: animation)
            transaction.disablesAnimations = disablesAnimations || motionPolicy == .disabled
            withTransaction(transaction) { paintedOwner = owner }
        }
    }

    @ContentBuilder private func backdropFill(_ paint: OverlayBackdropPaint) -> some View {
        let base = Rectangle().fill(theme.colors[paint.role].opacity(theme.elevation.metrics(for: paint.elevation).opacity))
        switch paint.material {
        case let material?: base.surface(material.surfaceTier, in: Rectangle(), elevation: .flat)
        case nil: base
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
        ForEach(controller.entries(in: band), id: \.entry.id) { item in
            OverlayCard(
                controller: controller, entry: item.entry, slotID: item.slotID, slotState: item.state, mountID: mountID, blocked: controller.isBlocked(item.entry.id, by: modalID),
                focusMode: item.entry.id == modalID ? focusMode : .inactive, focusStack: focusStack
            ).zIndex(Double(band.rawValue))
        }
    }
}

private struct OverlayCard: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @Environment(\.commandCenter) private var commands
    @FocusState private var keyboardFocus: UUID?
    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocus: Bool
    @State private var presentation: OverlayCardPresentation?
    @State private var footprint: CGSize?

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
        let contentID = presentation?.id
        let exposed = controller.isWindowActive && presentation?.hasAppeared == true && slotState.phase.isLive && slotState.isInstalled && !blocked
        let interactive = exposed && entry.interaction.acceptsInput
        let activation = controller.activationID
        let focus = interactive && isModal && focusMode != .inactive ? activation.map { OverlayCardFocus(activation: $0, mode: focusMode) } : nil
        let completionActivation = presentation?.isReady == true && slotState.needsEntranceCompletion && slotState.isInstalled ? activation : nil
        let phase: OverlayCardPhase =
            switch (slotState.phase, activation) {
            case (.presenting, let activation?): .entering(activation: activation)
            case (.awaitingCloseVeto, let activation?) where slotState.needsEntranceCompletion: .entering(activation: activation)
            case (.presented, let activation?), (.awaitingCloseVeto, let activation?): .restoring(activation: activation)
            case (.dismissing, _): .leaving
            case (.queued, _), (.presenting, nil), (.presented, nil), (.awaitingCloseVeto, nil), (.finished, _): .waiting
            }
        let disablesAnimations =
            switch phase {
            case .entering: slotState.entranceDisablesAnimations
            case .leaving: slotState.exitDisablesAnimations
            case .waiting, .restoring: true
            }
        let animated = motionPolicy.permitsCrossfade && !disablesAnimations && entry.transition != .instant

        ZStack {
            contentID.map { contentID in
                cardContent(isModal: isModal, interactive: interactive).environment(\.overlayContext, entry.context).environment(controller).onAppear {
                    switch presentation?.id {
                    case contentID:
                        presentation?.hasAppeared = true
                        controller.install(entry, mountID: mountID)
                    default: break
                    }
                }.onDisappear {
                    switch presentation?.id {
                    case contentID:
                        presentation?.hasAppeared = false
                        presentation?.isHovered = false
                    default: break
                    }
                }.onHoverIntent { hovered in
                    switch presentation?.id {
                    case contentID: presentation?.isHovered = hovered
                    default: break
                    }
                }.onGeometryChange(for: CGSize.self) { proxy in
                    OverlayCanvasClip.clamp(proxy.size)
                } action: { size in
                    switch presentation?.id {
                    case contentID: footprint = size
                    default: break
                    }
                }.id(contentID).transition(entry.transition.policyTransition(policy: animated ? motionPolicy : .disabled))
            }
        }.frame(
            minWidth: contentID == nil ? footprint?.width : nil, maxWidth: entry.layout.maxWidth ?? OverlayCanvasClip.maximumExtent, minHeight: contentID == nil ? footprint?.height : nil,
            maxHeight: entry.layout.maxHeight ?? OverlayCanvasClip.maximumExtent
        ).disabled(!interactive).allowsHitTesting(interactive).accessibilityHidden(!exposed).onChange(of: phase, initial: true) { _, nextPhase in
            let animation = animated ? theme.motion.animation(for: .snappy, policy: motionPolicy) : nil
            var transaction = Transaction(animation: animation)
            transaction.disablesAnimations = !animated
            switch (nextPhase, presentation) {
            case (.waiting, .some) where !slotState.isInstalled: withTransaction(transaction) { presentation = nil }
            case (.entering, nil) where controller.canInstall(entry, mountID: mountID):
                let incoming = OverlayCardPresentation(isSettled: false)
                transaction.addAnimationCompletion(criteria: .removed) {
                    switch presentation?.id {
                    case incoming.id: presentation?.isSettled = true
                    default: break
                    }
                }
                withTransaction(transaction) { presentation = incoming }
            case (.restoring, nil) where controller.canInstall(entry, mountID: mountID): withTransaction(transaction) { presentation = OverlayCardPresentation(isSettled: true) }
            case (.entering, let existing?) where existing.hasAppeared, (.restoring, let existing?) where existing.hasAppeared: controller.install(entry, mountID: mountID)
            case (.leaving, _):
                transaction.addAnimationCompletion(criteria: .removed) { controller.didRemove(entry, mountID: mountID) }
                withTransaction(transaction) { presentation = nil }
            default: break
            }
        }.onChange(of: completionActivation) { _, current in
            switch current {
            case let active? where presentation?.isReady == true && controller.activationID == active: controller.didPresent(entry, mountID: mountID)
            default: break
            }
        }.onChange(of: interactive && presentation?.isHovered == true ? activation : nil) { _, active in controller.hover(active != nil, over: entry, mountID: mountID) }.onChange(of: focus) {
            previous, current in
            switch current {
            case let current?
            where presentation?.hasAppeared == true && controller.mountID == mountID && controller.activationID == current.activation && controller.isWindowActive
                && controller.modalEntryID == entry.id && entry.context.phase.isLive:
                switch previous?.activation {
                case current.activation: break
                default: accessibilityFocus = true
                }
                keyboardFocus = current.mode == .withKeyboard ? entry.id : nil
            default:
                keyboardFocus = nil
                accessibilityFocus = false
            }
        }.onChange(of: keyboardFocus) { _, focusedID in
            switch focusedID {
            case nil: entry.context.disarmEscape()
            default: break
            }
        }.layoutValue(
            key: OverlayCardPosition.self, value: OverlayCardPosition(id: entry.id, slot: slotID, band: slotState.request.band, placement: entry.layout.placement, isDeparting: phase == .leaving))
    }

    @ContentBuilder private func cardContent(isModal: Bool, interactive: Bool) -> some View {
        let card = entry.renderedContent.modifier(OverlayEscapeCue(context: entry.context)).modifier(
            OverlayGestureModifier(gesture: entry.gesture, isEnabled: interactive && entry.allowsInteractiveDismissal) { controller.exit(entry, mountID: mountID, reason: .gesture) }
        ).background { Color.clear.contentShape(.rect).onTapGesture {}.allowsHitTesting(isModal).accessibilityHidden(true) }.accessibilityElement(children: .contain).accessibilityAddTraits(
            isModal ? .isModal : []
        ).accessibilityFocused($accessibilityFocus).focusable(isModal && interactive && focusMode == .withKeyboard).focusEffectDisabled().focused($keyboardFocus, equals: entry.id).accessibilityAction(
            .escape
        ) { controller.exit(entry, mountID: mountID, reason: .escape) }
        switch entry.interaction {
        case .modal:
            card.focusTrap(isActive: interactive && focusMode == .withKeyboard, restoreStack: focusStack) { [commands] in commands?.mayRestoreWindowFocus ?? true }
        case .nonmodal, .passive: card
        }
    }
}

private struct OverlayGroupLayout: Layout {
    // --- [TYPES]

    struct Placement {
        let origin: CGPoint
        let proposal: ProposedViewSize
    }

    private struct Group: Hashable {
        let band: OverlayBand
        let placement: OverlayPlacement
    }

    private struct Row {
        let cards: [(view: LayoutSubview, position: OverlayCardPosition)]
        let spacing: ViewSpacing
        let flexibility: CGFloat
    }

    private struct MeasuredRow {
        let cards: [(id: UUID, dimensions: ViewDimensions)]
        let proposal: ProposedViewSize
        let above: CGFloat
        let below: CGFloat

        var height: CGFloat { above + below }
    }

    // --- [LAYOUT]

    func makeCache(subviews _: Subviews) -> [UUID: Placement] { [:] }

    func updateCache(_ cache: inout [UUID: Placement], subviews: Subviews) {
        let retained = Set(subviews.compactMap { view in view[OverlayCardPosition.self]?.id })
        cache = cache.filter { pair in retained.contains(pair.key) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout [UUID: Placement]) -> CGSize {
        CGSize(width: OverlayCanvasClip.clamp(proposal.width), height: OverlayCanvasClip.clamp(proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout [UUID: Placement]) {
        let cards: [(view: LayoutSubview, position: OverlayCardPosition)] = subviews.compactMap { view in view[OverlayCardPosition.self].map { position in (view, position) } }
        let maximum = ProposedViewSize(bounds.size)
        subviews.first { $0[OverlayCardPosition.self] == nil }?.place(at: bounds.origin, anchor: .topLeading, proposal: maximum)
        let active = cards.filter { card in !card.position.isDeparting || cache[card.position.id] == nil }
        OrderedDictionary(grouping: active, by: { card in Group(band: card.position.band, placement: card.position.placement) }).forEach { group, alignedCards in
            let grouped = OrderedDictionary(grouping: alignedCards, by: \.position.slot).values
            let minimum = ProposedViewSize(width: bounds.width, height: 0)
            let rows = grouped.map { rowCards in
                let spacing = rowCards.reduce(ViewSpacing.zero) { accumulated, card in accumulated.union(card.view.spacing) }
                let flexibility: CGFloat =
                    grouped.count > 1 ? (rowCards.lazy.map { $0.view.sizeThatFits(maximum).height }.max() ?? 0) - (rowCards.lazy.map { $0.view.sizeThatFits(minimum).height }.max() ?? 0) : 0
                return Row(cards: rowCards, spacing: spacing, flexibility: flexibility)
            }
            let gaps = rows.adjacentPairs().map { upper, lower in upper.spacing.distance(to: lower.spacing, along: .vertical) }
            let alignment = group.placement.alignment
            let measured = measure(rows, width: bounds.width, height: max(0, bounds.height - gaps.reduce(0, +)), guide: alignment.vertical)
            cache.merge(placements(measured, gaps: gaps, size: bounds.size, alignment: alignment)) { _, current in current }
        }
        cards.forEach { card in
            switch cache[card.position.id] {
            case let placement?:
                let origin = CGPoint(x: bounds.minX + placement.origin.x, y: bounds.minY + placement.origin.y)
                card.view.place(at: origin, anchor: .topLeading, proposal: placement.proposal)
            case nil: break
            }
        }
    }

    private func measure(_ rows: [Row], width: CGFloat, height: CGFloat, guide: VerticalAlignment) -> [MeasuredRow] {
        let indices = rows.indices.sorted { lhs, rhs in rows[lhs].flexibility < rows[rhs].flexibility }
        let measurements = indices.enumerated().lazy.reductions((remaining: height, row: nil as (Int, MeasuredRow)?)) { step, element in
            let (offset, index) = element
            let proposal = ProposedViewSize(width: width, height: max(0, step.remaining) / CGFloat(rows.count - offset))
            let cards: [(id: UUID, dimensions: ViewDimensions)] = rows[index].cards.map { card in (card.position.id, card.view.dimensions(in: proposal)) }
            let above = cards.lazy.map { $0.dimensions[guide] }.max() ?? 0
            let below = cards.lazy.map { $0.dimensions.height - $0.dimensions[guide] }.max() ?? 0
            let row = MeasuredRow(cards: cards, proposal: proposal, above: above, below: below)
            return (step.remaining - row.height, (index, row))
        }
        let byIndex = Dictionary(uniqueKeysWithValues: measurements.compactMap(\.row))
        return rows.indices.compactMap { byIndex[$0] }
    }

    private func placements(_ rows: [MeasuredRow], gaps: [CGFloat], size: CGSize, alignment: Alignment) -> [UUID: Placement] {
        let horizontal = alignment.horizontal
        let vertical = alignment.vertical
        let cards = rows.lazy.flatMap(\.cards)
        let leading = cards.map { $0.dimensions[horizontal] }.max() ?? 0
        let trailing = cards.map { $0.dimensions.width - $0.dimensions[horizontal] }.max() ?? 0
        let heights = rows.enumerated().map { index, row in row.height + (index < gaps.count ? gaps[index] : 0) }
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
        let alignedX = (size.width - leading - trailing) * xFraction + leading
        let top = (size.height - heights.reduce(0, +)) * yFraction
        return Dictionary(
            uniqueKeysWithValues: zip(rows, heights.lazy.reductions(top, +)).flatMap { row, top in
                row.cards.map { id, dimensions in
                    let origin = CGPoint(x: alignedX - dimensions[horizontal], y: top + row.above - dimensions[vertical])
                    return (id, Placement(origin: origin, proposal: row.proposal))
                }
            })
    }
}

private struct OverlayBindingModifier<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    @Environment(OverlayController.self) private var scopedController: OverlayController?
    @Environment(\.overlayContext) private var context
    @State private var source = BoundItemSource()
    let id: ID?
    let controller: OverlayController?
    let disablesAnimations: Bool
    let descriptor: OverlayDescriptor<Void>
    let identify: @MainActor (Item) -> ID
    let read: @MainActor () -> Item?
    let clear: @MainActor () -> Void
    let build: @MainActor (Item) -> Card

    func body(content: Content) -> some View {
        let activeController = controller ?? scopedController
        let intent = OverlayBindingIntent(id: id, controller: activeController.map(ObjectIdentifier.init), parent: context?.parentID(for: activeController))
        content.onChange(of: intent, initial: true) { _, next in
            switch (next.id, read(), activeController) {
            case (let expected?, let item?, let owner?) where identify(item) == expected:
                source.submit(
                    controller: owner, parentID: next.parent, disablesAnimations: disablesAnimations, descriptor: descriptor,
                    clearBinding: {
                        switch read().map(identify) {
                        case expected: clear()
                        default: break
                        }
                    }
                ) { build(item) }
            case (nil, nil, _), (_, _, nil): source.withdraw(disablesAnimations: disablesAnimations)
            default: break
            }
        }.onDisappear { source.withdraw() }
    }
}

private struct TooltipPanelCard: View {
    @Environment(\.theme) private var inheritedTheme
    let text: LocalizedStringResource
    let shortcut: String?
    let fallbackTheme: Theme?

    var body: some View {
        let theme = fallbackTheme ?? inheritedTheme
        return HStack(spacing: theme.spacing.sm) {
            Text(text).font(theme.typography.callout)
            (shortcut?.isEmpty == false ? shortcut : nil).map { shortcut in
                Text(shortcut).font(theme.typography.caption.monospaced()).foregroundStyle(.secondary).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xxs).surface(
                    .selection(strength: .highlight), in: theme.surfaceShape(.control))
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.card)).environment(\.theme, theme)
    }
}

private struct TooltipAnchorProbe: NSViewRepresentable {
    let onFrameChange: @MainActor (NSView, CGRect) -> Void

    func makeNSView(context _: Context) -> ProbeView { ProbeView(onFrameChange: onFrameChange) }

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

        @available(*, unavailable) required init?(coder _: NSCoder) { nil }

        override func layout() {
            super.layout()
            reportFrame()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportFrame()
        }

        func reportFrame() {
            let screenRect = unsafe window?.convertToScreen(convert(bounds, to: nil)) ?? .zero
            switch lastReported {
            case screenRect: break
            default:
                lastReported = screenRect
                onFrameChange(self, screenRect)
            }
        }
    }
}

private struct SurfaceTooltipModifier: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.theme) private var theme
    @Environment(WindowScope.self) private var scope: WindowScope?
    @Environment(OverlayController.self) private var controller: OverlayController?
    @State private var session = TooltipPanelSession()

    let text: LocalizedStringResource
    let shortcut: String?
    let placement: Edge
    let dwell: HoverDwell
    let clock: OverlayClock

    func body(content: Content) -> some View {
        let canShow = isEnabled && !renderActivity.isPaused
        content.background { TooltipAnchorProbe { view, rect in session.updateAnchor(view: view, rect: rect, edge: placement) }.allowsHitTesting(false).accessibilityHidden(true) }.onHoverIntent(
            dwell: dwell
        ) { engaged in
            switch (engaged, isEnabled, renderActivity) {
            case (true, true, .active), (true, true, .throttled): session.present(controller: controller, scope: scope, text: text, shortcut: shortcut, edge: placement, theme: theme, clock: clock)
            default: session.dismiss()
            }
        }.suppressesPointerHover(!canShow).onWindowEvent(onWindowChange: { _ in session.dismiss() }) { event, _ in
            switch event {
            case .moved, .resized, .resignedKey, .willClose: session.dismiss()
            default: break
            }
        }.onChange(of: controller.map(ObjectIdentifier.init)) { _, _ in session.dismiss() }.onDisappear { session.dismiss() }
    }
}
