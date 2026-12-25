internal import Algorithms
internal import AppKit
public import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowRoot<Content: View>: View {
    @Environment(\.overlayFocusStack) private var enclosing
    @State private var owned = OwnedOverlays()

    private let controller: OverlayController?
    private let page: NavigationPage?
    private let content: Content

    public init(overlays: OverlayController? = nil, page: NavigationPage? = nil, @ContentBuilder content: () -> Content) {
        controller = overlays
        self.page = page
        self.content = content()
    }

    public var body: some View {
        switch controller ?? (enclosing == nil ? owned.controller : nil) {
        case let controller?: OverlayHost(controller: controller, page: page, content: content).observeWindow()
        case nil: content.transformEnvironment(\.navigationPage) { inherited in inherited = page ?? inherited }
        }
    }
}

@MainActor private final class OwnedOverlays {
    let controller = OverlayController()

    isolated deinit { controller.invalidate() }
}

// --- [HOSTING]

private struct OverlayHost<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.commandCenter) private var inheritedCommands
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.overlayPresentation) private var enclosing
    @Environment(\.actionTriggerCenter) private var inheritedTriggers
    @Environment(\.overlayFocusStack) private var inheritedFocusStack
    @Environment(\.windowInputTracker) private var inheritedInputTracker
    @Environment(\.windowObserver) private var windowObserver
    @State private var root = UUID()
    @State private var commands = CommandCenter()
    @State private var triggers = ActionTriggerCenter()
    @State private var focusStack = FocusRestoreStack()
    @State private var ownPage = NavigationPage()

    let controller: OverlayController
    let page: NavigationPage?
    let content: Content

    var body: some View {
        let window = windowObserver?.window
        let input = OverlayInput(window: window, observer: windowObserver, scenePhase: scenePhase)
        let isVisible = windowObserver.map { $0.isVisible && !$0.isOccluded } == true
        let activity = renderActivity.merged(with: window == nil || isVisible ? .active : .paused)
        let exposure: OverlaySchedule.Exposure = input == .hidden ? .hidden : .visible(acceptsInput: input != .display, activity: activity)
        let tracker = window.map(FocusModalityTracker.for)
        let isSameWindow = tracker != nil && tracker === inheritedInputTracker
        let focusStack = commands.windowFocusStack ?? (isSameWindow ? inheritedFocusStack : nil) ?? focusStack
        let inherited = inheritedInputTracker == nil || isSameWindow ? inheritedTriggers : nil
        let hasModal = controller.modal != nil
        let takesKeys = isEnabled && input == .keyboard && commands.ownsWindowInput

        content.disabled(hasModal).allowsHitTesting(!hasModal).accessibilityHidden(hasModal).overlay { OverlayCanvas(controller: controller, focusStack: focusStack, takesKeys: takesKeys) }
            .windowCommandScope(commands, admission: isEnabled && commandScopeDepth != nil ? input.admission : .inactive, parent: inheritedCommands, context: enclosing).commandPalette(
                using: controller, commands: commands
            ).environment(controller).environment(\.navigationPage, page ?? ownPage).environment(\.actionTriggerCenter, inherited ?? commands.windowActionTriggers ?? triggers).environment(
                \.overlayFocusStack, focusStack
            ).environment(\.windowFocusModality, tracker?.modality ?? .pointer).environment(\.windowInputTracker, tracker).environment(\.renderActivity, activity).captureWindowScope(controller.scope)
            .observingSystemColors().onExitCommand(perform: takesKeys && controller.consumesEscape ? { controller.escape() } : nil).onChange(
                of: OverlayMount(window: window.map(ObjectIdentifier.init), exposure: exposure, controller: ObjectIdentifier(controller), isFree: controller.isAttached), initial: true
            ) { controller.mount(window, exposure: exposure, from: root) }.onDisappear { controller.mount(nil, exposure: .hidden, from: root) }
    }
}

private struct OverlayMount: Equatable {
    let window: ObjectIdentifier?
    let exposure: OverlaySchedule.Exposure
    let controller: ObjectIdentifier
    let isFree: Bool
}

private enum OverlayInput {
    case hidden
    case display
    case pointer
    case keyboard

    @MainActor init(window: NSWindow?, observer: WindowObserver?, scenePhase: ScenePhase) {
        let isPanel = (window as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
        let isActive = observer?.isActiveApplication == true
        self =
            switch (window, observer) {
            case (let window?, let observer?) where observer.isVisible && !observer.isOccluded:
                switch (observer.isKey && (isPanel || isActive), isPanel || (isActive && scenePhase == .active && !window.canBecomeKey)) {
                case (true, _): .keyboard
                case (false, true): window.ignoresMouseEvents ? .display : .pointer
                case (false, false): .hidden
                }
            default: .hidden
            }
    }

    var admission: WindowCommandAdmission {
        switch self {
        case .keyboard: .keyboard
        case .pointer: .pointer
        case .hidden, .display: .inactive
        }
    }
}

// --- [CANVAS]

private struct OverlayCanvas: View {
    let controller: OverlayController
    let focusStack: FocusRestoreStack
    let takesKeys: Bool

    var body: some View {
        let groups = OrderedDictionary(grouping: controller.cards) { OverlayGroup(band: $0.lane.band, placement: $0.placement) }
        ZStack {
            controller.backdrop.map { backdrop in OverlayBackdrop(controller: controller, backdrop: backdrop).zIndex(Double(Overlay.Band.backdrop.rawValue) - 0.5).transition(.opacity) }
            ForEach(groups.elements, id: \.key) { group, cards in
                Placed(placement: group.placement) { OverlayStack(controller: controller, placement: group.placement, cards: cards, focusStack: focusStack, takesKeys: takesKeys) }.zIndex(
                    Double(group.band.rawValue))
            }
        }.coordinateSpace(.named(OverlaySpace.canvas))
    }
}

private enum OverlaySpace: Hashable { case canvas }

private struct OverlayGroup: Hashable {
    let band: Overlay.Band
    let placement: UnitPoint
}

private struct Placed: Layout {
    let placement: UnitPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let room = ProposedViewSize(bounds.size)
        subviews.forEach { $0.place(at: CGPoint(x: bounds.minX + bounds.width * placement.x, y: bounds.minY + bounds.height * placement.y), anchor: placement, proposal: room) }
    }
}

private struct OverlayStack: View {
    private struct Slot: Identifiable {
        let id: Tagged<OverlaySchedule.Slot, UUID>
        let depth: Int
        let cards: [OverlayController.Card]
    }

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.accessibilityVoiceOverEnabled) private var isSpoken
    @State private var isHovered = false
    @FocusState private var holdsFocus: Bool

    let controller: OverlayController
    let placement: UnitPoint
    let cards: [OverlayController.Card]
    let focusStack: FocusRestoreStack
    let takesKeys: Bool

    var body: some View {
        let slots = OrderedDictionary(grouping: cards, by: \.slot).elements
        let arrangement = cards.last?.lane.arrangement ?? .column()
        let isFolded = arrangement.deck != nil && !(isHovered || holdsFocus || isSpoken)
        let layout = arrangement.layout(at: placement, isFolded: isFolded)
        let liesAtTop = placement.y < 0.5
        let stacked = slots.enumerated().map { place, slot in Slot(id: slot.key, depth: slots.count - 1 - place, cards: slot.value) }
        let shown: [Slot] = arrangement.placesNewestFirst(at: placement) ? stacked.reversed() : stacked
        let lanes = OrderedDictionary(grouping: cards, by: \.lane.id).values.compactMap(\.last?.lane)
        let held = HeldBackCards(controller: controller, lanes: lanes.filter { $0.expandedCapacity != nil }, isBlocked: cards.allSatisfy(\.isBlocked))

        VStack(alignment: placement.alignment.horizontal, spacing: theme.spacing.xs) {
            liesAtTop ? nil : held
            layout { ForEach(shown) { slot in stack(slot, foldedIn: isFolded ? arrangement.deck : nil) } }.onHoverIntent(dwell: HoverDwell(exitDelay: arrangement.deck?.foldDelay ?? .zero)) {
                isHovered = $0 && arrangement.deck != nil
            }.focused($holdsFocus)
            liesAtTop ? held : nil
        }.animation(theme.motion.animation(.snappy, policy: motionPolicy), value: isFolded)
    }

    private func stack(_ slot: Slot, foldedIn deck: Overlay.Deck?) -> some View {
        ZStack {
            ForEach(slot.cards) { card in
                controller.presentation(card.id).map {
                    OverlayCard(controller: controller, card: card, presentation: $0, focusStack: focusStack, takesKeys: takesKeys, isCovered: deck != nil && slot.depth > 0)
                }
            }
        }.scaleEffect(deck?.scale(at: slot.depth) ?? 1, anchor: placement.y < 0.5 ? .bottom : .top).opacity(deck?.shows(slot.depth) == false ? 0 : 1).zIndex(-Double(slot.depth)).layoutValue(
            key: OverlayDepth.self, value: slot.depth)
    }
}

private struct HeldBackCards: View {
    @Environment(\.theme) private var theme

    let controller: OverlayController
    let lanes: [Overlay.Lane]
    let isBlocked: Bool

    var body: some View {
        ForEach(lanes) { lane in
            controller.heldBack[lane.id].map { count in
                Button {
                    controller.expand(lane.id)
                } label: {
                    Text("\(count) more", bundle: .module).font(theme.typography.caption).monospacedDigit().padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(
                        .panel, in: Capsule())
                }.buttonStyle(.plain).disabled(isBlocked || lane.capacity >= lane.expandedCapacity ?? 0).transition(.opacity)
            }
        }
    }
}

struct FittedLayout: Layout {
    let maxWidth: CGFloat?
    let maxHeight: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let bounded = ProposedViewSize(width: [proposal.width, maxWidth].lazy.compacted().min(), height: [proposal.height, maxHeight].lazy.compacted().min())
        return subviews.first?.sizeThatFits(bounded) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { $0.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

// --- [BACKDROPS]

private struct OverlayBackdrop: View {
    @Environment(\.theme) private var theme

    let controller: OverlayController
    let backdrop: OverlayController.Backdrop

    var body: some View {
        let style = backdrop.style
        ZStack {
            Rectangle().fill(.theme(style.role).opacity(theme.elevation[style.elevation].map(\.opacity).max() ?? 0)).background {
                style.surface.map { Color.clear.surface($0, in: Rectangle(), elevation: .flat) }
            }.opacity(controller.presentation(backdrop.id)?.backdropOpacity ?? 1).id(style).transition(.opacity).allowsHitTesting(false)
            Color.clear.contentShape(.rect).onTapGesture { (style.dismissesOnTap ? controller : nil)?.dismiss(backdrop.id, reason: .backdrop) }.gesture(WindowDragGesture())
                .allowsWindowActivationEvents().allowsHitTesting(backdrop.isLive)
        }.ignoresSafeArea().accessibilityHidden(true)
    }
}

// --- [CARDS]

private struct OverlayCard: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.commandCenter) private var commands
    @FocusState private var hasFocus: Bool
    @AccessibilityFocusState(for: .voiceOver) private var hasVoiceOver: Bool

    let controller: OverlayController
    let card: OverlayController.Card
    let presentation: Overlay.Presentation
    let focusStack: FocusRestoreStack
    let takesKeys: Bool
    let isCovered: Bool

    var body: some View {
        let overlay = presentation.overlay
        let isModal = overlay.interaction.isModal
        let isExposed = controller.host.exposure.isVisible && !card.isBlocked
        let isInteractive = isExposed && !isCovered && overlay.interaction.acceptsInput && controller.host.exposure.acceptsInput
        let isFront = isInteractive && isModal && controller.modal == card.id
        let transition =
            overlay.transition.map { motionPolicy == .system ? $0() : motionPolicy == .reduced ? AnyTransition(OpacityTransition()) : AnyTransition(IdentityTransition()) }
            ?? AnyTransition(IdentityTransition())

        OverlayBody(presentation: presentation, isInteractive: isInteractive).background { Color.clear.contentShape(.rect).onTapGesture {}.allowsHitTesting(isModal).accessibilityHidden(true) }
            .accessibilityElement(children: .contain).accessibilityAddTraits(isModal ? .isModal : []).accessibilityFocused($hasVoiceOver).focusable(isFront && takesKeys).focusEffectDisabled().focused(
                $hasFocus
            ).focusTrap(isActive: isFront && takesKeys, restoreStack: focusStack) { [commands] in commands?.mayRestoreWindowFocus ?? true }.accessibilityAction(.escape) { controller.escape(card.id) }
            .disabled(!isInteractive).allowsHitTesting(isInteractive).accessibilityHidden(!isExposed).onHoverIntent { controller.hover($0 && isInteractive, over: card.id) }.onChange(
                of: OverlayFocus(isFront: isFront, takesKeys: takesKeys), initial: true
            ) { previous, current in
                hasFocus = current.isFront && current.takesKeys
                hasVoiceOver = current.isFront && (hasVoiceOver || !previous.isFront || previous == current)
            }.onChange(of: hasFocus) { _, focused in (focused ? nil : controller)?.disarmEscape(card.id) }.onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(OverlaySpace.canvas))
            } action: { frame in
                controller.place(card.id, at: frame)
            }.transition(transition)
    }
}

private struct OverlayFocus: Equatable {
    let isFront: Bool
    let takesKeys: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var overlayFocusStack: FocusRestoreStack? }
