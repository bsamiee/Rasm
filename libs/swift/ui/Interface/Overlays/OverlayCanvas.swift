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
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.commandCenter) private var inheritedCommands
    @Environment(\.commandScopeDepth) private var commandScopeDepth
    @Environment(\.overlayPresentation) private var enclosing
    @Environment(\.overlayFocusStack) private var inheritedFocusStack
    @Environment(\.windowInputTracker) private var inheritedInputTracker
    @Environment(\.windowObserver) private var windowObserver
    @State private var root = UUID()
    @State private var commands = CommandCenter()
    @State private var focusStack = FocusRestoreStack()
    @State private var ownPage = NavigationPage()
    @State private var hoverSession = HoverSession()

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
        let hasModal = controller.modal != nil
        let takesKeys = isEnabled && input == .keyboard && commands.ownsWindowInput

        content.disabled(hasModal).allowsHitTesting(!hasModal).accessibilityHidden(hasModal).overlayPreferenceValue(OverlayBarKey.self) { marks in
            GeometryReader { proxy in
                let isMirrored = layoutDirection == .rightToLeft
                let bars = marks.map { mark in
                    let frame = proxy[mark.bounds]
                    return OverlayBar(frame: CGRect(x: isMirrored ? proxy.size.width - frame.maxX : frame.minX, y: frame.minY, width: frame.width, height: frame.height), edges: mark.edges)
                }
                OverlayCanvas(controller: controller, bars: bars, focusStack: focusStack, takesKeys: takesKeys)
            }
        }.windowCommandScope(commands, admission: isEnabled && commandScopeDepth != nil ? input.admission : .inactive, parent: inheritedCommands, context: enclosing).commandPalette(
            using: controller, commands: commands
        ).environment(controller).environment(\.navigationPage, page ?? ownPage).environment(\.hoverSession, hoverSession).environment(\.overlayFocusStack, focusStack).environment(
            \.windowFocusModality, tracker?.modality ?? .pointer
        ).environment(\.windowInputTracker, tracker).environment(\.renderActivity, activity).captureWindowScope(controller.scope).observingSystemColors().onExitCommand(
            perform: takesKeys && controller.consumesEscape ? { controller.escape() } : nil
        ).onChange(of: OverlayMount(window: window.map(ObjectIdentifier.init), exposure: exposure, controller: ObjectIdentifier(controller), isFree: controller.isAttached), initial: true) {
            controller.mount(window, exposure: exposure, from: root)
        }.onDisappear { controller.mount(nil, exposure: .hidden, from: root) }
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
    @Environment(\.theme) private var theme

    let controller: OverlayController
    let bars: [OverlayBar]
    let focusStack: FocusRestoreStack
    let takesKeys: Bool

    var body: some View {
        let groups = OrderedDictionary(grouping: controller.cards.filter { !$0.isInPanel }) { OverlayGroup(band: $0.lane.band, placement: $0.placement) }
        ZStack {
            controller.backdrop.map { backdrop in OverlayBackdrop(controller: controller, backdrop: backdrop).zIndex(Double(Overlay.Band.backdrop.rawValue) - 0.5).transition(.opacity) }
            ForEach(groups.elements, id: \.key) { group, cards in
                Placed(placement: group.placement, bars: bars, gap: theme.spacing.sm) {
                    OverlayStack(controller: controller, placement: group.placement, cards: cards, focusStack: focusStack, takesKeys: takesKeys, exposure: controller.host.exposure)
                }.zIndex(Double(group.band.rawValue))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background { ScreenAnchorProbe(anchor: controller.canvas).allowsHitTesting(false).accessibilityHidden(true) }.coordinateSpace(
            .named(OverlaySpace.canvas))
    }
}

private struct OverlayGroup: Hashable {
    let band: Overlay.Band
    let placement: UnitPoint
}

private struct Placed: Layout {
    let placement: UnitPoint
    let bars: [OverlayBar]
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { subview in
            let size = subview.sizeThatFits(ProposedViewSize(bounds.size))
            let room = bars.room(for: size, in: CGRect(origin: .zero, size: bounds.size), at: placement, gap: gap).offsetBy(dx: bounds.minX, dy: bounds.minY)
            subview.place(at: CGPoint(x: room.minX + room.width * placement.x, y: room.minY + room.height * placement.y), anchor: placement, proposal: ProposedViewSize(room.size))
        }
    }
}

private struct LeavingCard: LayoutValueKey { static let defaultValue = false }

private struct SlotLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let (standing, leaving) = subviews.partitioned { $0[LeavingCard.self] }
        let sizes = (standing.isEmpty ? leaving : standing).map { $0.sizeThatFits(proposal) }
        return CGSize(width: sizes.lazy.map(\.width).max() ?? 0, height: sizes.lazy.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { $0.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: proposal) }
    }
}

struct OverlayStack: View {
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
    let exposure: OverlaySchedule.Exposure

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
                isInside in isHovered = isInside && arrangement.deck != nil
            }.focused($holdsFocus)
            liesAtTop ? held : nil
        }.animation(theme.motion.animation(.snappy, policy: motionPolicy), value: isFolded)
    }

    private func stack(_ slot: Slot, foldedIn deck: Overlay.Deck?) -> some View {
        SlotLayout {
            ForEach(slot.cards) { card in
                controller.presentation(card.id).map { presentation in
                    OverlayCard(
                        controller: controller, card: card, presentation: presentation, focusStack: focusStack, takesKeys: takesKeys, exposure: exposure, isCovered: deck != nil && slot.depth > 0)
                }.zIndex(card.isLeaving && card.handoff == .fadeOut ? 1 : 0).layoutValue(key: LeavingCard.self, value: card.isLeaving)
            }
        }.scaleEffect(deck?.scale(at: slot.depth) ?? 1, anchor: placement.y < 0.5 ? .bottom : .top).opacity(deck?.shows(slot.depth) == false ? 0 : 1).zIndex(-Double(slot.depth)).layoutValue(
            key: OverlayDepth.self, value: slot.depth)
    }
}

struct OverlayPanelStack: View {
    private struct Shown: Equatable {
        let cards: [Overlay.Presentation.ID]
        let exposure: OverlaySchedule.Exposure
    }

    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.renderActivity) private var renderActivity
    @State private var focusStack = FocusRestoreStack()

    weak var controller: OverlayController?
    let lane: Overlay.Lane.ID
    let placement: UnitPoint

    var body: some View {
        let cards = controller?.cards.filter { $0.isInPanel && $0.lane.id == lane } ?? []
        let isVisible = windowObserver.map { $0.isVisible && !$0.isOccluded } == true
        let exposure: OverlaySchedule.Exposure = isVisible ? .visible(acceptsInput: true, activity: renderActivity) : .hidden
        controller.map { OverlayStack(controller: $0, placement: placement, cards: cards, focusStack: focusStack, takesKeys: false, exposure: exposure) }.coordinateSpace(.named(OverlaySpace.canvas))
            .onChange(of: Shown(cards: cards.map(\.id), exposure: exposure), initial: true) { _, shown in shown.cards.forEach { controller?.expose(shown.exposure, panel: $0) } }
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
    let maxWidth: Extent?
    let maxHeight: Extent?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let ideal = maxWidth == .content || maxHeight == .content ? subviews.first?.sizeThatFits(.unspecified) : nil
        let bounded = ProposedViewSize(width: limited(proposal.width, to: maxWidth, content: ideal?.width), height: limited(proposal.height, to: maxHeight, content: ideal?.height))
        return subviews.first?.sizeThatFits(bounded) ?? .zero
    }

    private func limited(_ room: CGFloat?, to limit: Extent?, content: CGFloat?) -> CGFloat? {
        switch limit {
        case .points(let length)?: min(length, room ?? length)
        case .fraction?, .content?: room.flatMap { room in limit?.resolve(in: room, content: content) } ?? room
        case nil: room
        }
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
                .allowsWindowActivationEvents().allowsHitTesting(backdrop.takesClicks)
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
    let exposure: OverlaySchedule.Exposure
    let isCovered: Bool

    var body: some View {
        let overlay = presentation.overlay
        let isModal = overlay.interaction.isModal
        let isExposed = exposure.isVisible && !card.isBlocked
        let isInteractive = isExposed && !isCovered && !card.isLeaving && overlay.interaction.acceptsInput && exposure.acceptsInput
        let isFront = isInteractive && isModal && controller.modal == card.id
        let own =
            overlay.transition.map { motionPolicy == .system ? $0() : motionPolicy == .reduced ? AnyTransition(OpacityTransition()) : AnyTransition(IdentityTransition()) }
            ?? AnyTransition(IdentityTransition())
        let transition = card.isLeaving ? AnyTransition.identity : card.handoff?.transition(insteadOf: own) ?? own

        OverlayBody(presentation: presentation, isInteractive: isInteractive).background { Color.clear.contentShape(.rect).onTapGesture {}.allowsHitTesting(isModal).accessibilityHidden(true) }
            .accessibilityElement(children: .contain).accessibilityAddTraits(isModal ? .isModal : []).accessibilityFocused($hasVoiceOver).focusable(isFront && takesKeys).focusEffectDisabled().focused(
                $hasFocus
            ).focusTrap(isActive: isFront && takesKeys, restoreStack: focusStack) { [commands] in commands?.mayRestoreWindowFocus ?? true }.accessibilityAction(.escape) { controller.escape(card.id) }
            .disabled(!isInteractive).allowsHitTesting(isInteractive).accessibilityHidden(!isExposed).onHoverIntent { controller.hover($0 && isInteractive, over: card.id) }.onChange(
                of: OverlayFocus(isFront: isFront, takesKeys: takesKeys), initial: true
            ) { previous, current in
                hasFocus = current.isFront && current.takesKeys
                hasVoiceOver = current.isFront && (hasVoiceOver || !previous.isFront || previous == current)
            }.onChange(of: hasFocus) { _, focused in (focused ? nil : controller)?.disarmEscape(card.id) }.onGeometryChange(for: CGRect.self) { [isInPanel = card.isInPanel] proxy in
                isInPanel ? proxy.frame(in: .global) : proxy.frame(in: .named(OverlaySpace.canvas))
            } action: { frame in
                controller.place(card.id, at: frame)
            }.opacity(card.isLeaving && card.handoff?.fadesLeavingCard == true ? 0 : 1).transition(transition).environment(\.overlayPresentation, presentation)
    }
}

private struct OverlayFocus: Equatable {
    let isFront: Bool
    let takesKeys: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var overlayFocusStack: FocusRestoreStack? }
