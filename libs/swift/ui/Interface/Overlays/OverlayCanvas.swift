internal import Algorithms
internal import AppKit
public import Foundation
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROOT]

public struct WindowRoot<Content: View>: View {
    @Environment(\.overlayFocusStack) private var enclosing

    private let controller: OverlayController?
    private let page: NavigationPage?
    private let content: Content

    public init(overlays: OverlayController? = nil, page: NavigationPage? = nil, @ContentBuilder content: () -> Content) {
        controller = overlays
        self.page = page
        self.content = content()
    }

    public var body: some View {
        switch (controller, enclosing, page) {
        case (let controller?, _, _): OverlayHost(controller: controller, page: page, content: content).observeWindow()
        case (nil, nil, _): OwnedRoot(page: page, content: content)
        case (nil, .some, let page?): content.modifier(WindowPage(page: page))
        case (nil, .some, nil): content
        }
    }
}

@MainActor private final class RootOwner {
    let controller = OverlayController()

    isolated deinit { controller.invalidate() }
}

private struct OwnedRoot<Content: View>: View {
    @State private var owner = RootOwner()

    let page: NavigationPage?
    let content: Content

    var body: some View { OverlayHost(controller: owner.controller, page: page, content: content).observeWindow() }
}

// --- [CLAIMS]

private struct WindowPage: ViewModifier {
    @MainActor private final class Claim {
        private var held: (page: NavigationPage, id: UUID)?

        isolated deinit { move(to: nil, in: nil) }

        func move(to page: NavigationPage?, in attachment: WindowAttachment?) {
            held?.page.releaseWindow(held?.id)
            held = page.flatMap { page in attachment.flatMap(page.claimWindow).map { (page, $0) } }
        }
    }

    private struct Site: Equatable {
        let page: ObjectIdentifier
        let attachment: UUID?
    }

    @Environment(WindowAttachment.self) private var attachment: WindowAttachment?

    @State private var claim = Claim()

    let page: NavigationPage

    func body(content: Content) -> some View {
        content.environment(\.navigationPage, page).onChange(of: Site(page: ObjectIdentifier(page), attachment: attachment?.id), initial: true) { claim.move(to: page, in: attachment) }.onDisappear {
            claim.move(to: nil, in: nil)
        }
    }
}

@MainActor private final class OverlayInstallation {
    private(set) var token = UUID()
    private weak var controller: OverlayController?
    private var attachmentID: UUID?

    isolated deinit { controller?.mount(nil, exposure: .hidden, from: token) }

    func mount(_ next: OverlayController, in attachment: WindowAttachment?, exposure: OverlaySchedule.Exposure) {
        switch controller {
        case let current? where current === next && attachmentID == attachment?.id: ()
        case let previous:
            previous?.mount(nil, exposure: .hidden, from: token)
            (controller, attachmentID, token) = (next, attachment?.id, UUID())
        }
        next.mount(attachment?.window, exposure: exposure, from: token)
    }

    func withdraw() {
        controller?.mount(nil, exposure: .hidden, from: token)
        controller = nil
    }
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
    @Environment(WindowAttachment.self) private var attachment: WindowAttachment?

    @State private var installation = OverlayInstallation()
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
        }.windowCommandScope(
            commands, admission: isEnabled && commandScopeDepth != nil ? input.admission : .inactive, parent: isSameWindow ? inheritedCommands : nil, context: isSameWindow ? enclosing : nil
        ).commandPalette(using: controller, commands: commands).environment(controller).modifier(WindowPage(page: page ?? ownPage)).environment(\.hoverSession, hoverSession).environment(
            \.overlayFocusStack, focusStack
        ).environment(\.windowFocusModality, tracker?.modality ?? .pointer).environment(\.windowInputTracker, tracker).environment(\.renderActivity, activity).captureWindowScope(controller.scope)
            .observingSystemColors().onExitCommand(perform: takesKeys && controller.consumesEscape ? { _ = controller.routeEscape() } : nil).onChange(of: takesKeys) { controller.disarmEscape() }
            .onAppear(perform: mount).onChange(
                of: OverlayMount(attachment: attachment?.id, exposure: exposure, controller: ObjectIdentifier(controller), isAvailable: controller.canMount(from: installation.token))
            ) { mount() }.onDisappear { installation.withdraw() }
    }

    private var exposure: OverlaySchedule.Exposure {
        let input = OverlayInput(window: windowObserver?.window, observer: windowObserver, scenePhase: scenePhase)
        return input == .hidden ? .hidden : .visible(acceptsInput: isEnabled && input != .display, activity: activity)
    }

    private var activity: RenderActivity { renderActivity.merged(with: windowObserver.map { $0.window == nil || $0.isVisible && !$0.isOccluded } == false ? .paused : .active) }

    private func mount() { installation.mount(controller, in: attachment, exposure: exposure) }
}

private struct OverlayMount: Equatable {
    let attachment: UUID?
    let exposure: OverlaySchedule.Exposure
    let controller: ObjectIdentifier
    let isAvailable: Bool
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
                case (false, false): .display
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
        let groups = OrderedDictionary(grouping: controller.cards) { OverlayGroup(band: $0.lane.band, placement: $0.placement) }
        ZStack {
            controller.backdrop.map { backdrop in OverlayBackdrop(controller: controller, backdrop: backdrop).zIndex(Double(Overlay.Band.backdrop.rawValue) - 0.5).transition(.opacity) }
            ForEach(groups.elements, id: \.key) { group, cards in
                Placed(placement: group.placement, bars: bars, gap: theme.spacing.sm) {
                    OverlayStack(controller: controller, placement: group.placement, cards: cards, focusStack: focusStack, takesKeys: takesKeys)
                }.zIndex(Double(group.band.rawValue))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).windowAnchor(controller.canvas.follow).coordinateSpace(.named(OverlaySpace.canvas))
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

struct OverlayStack: View {
    private struct Slot: Identifiable {
        let id: Tagged<OverlaySchedule.Slot, UUID>
        let depth: Int
        let cards: [OverlayController.Card]
    }

    @Environment(\.theme) private var theme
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
        let front = cards.last { !$0.isLeaving && !$0.isBlocked }
        let arrangement = front?.lane.arrangement ?? cards.last?.lane.arrangement ?? .column()
        let isFolded = arrangement.deck != nil && !(isHovered || holdsFocus || isSpoken)
        let layout = arrangement.layout(at: placement, isFolded: isFolded)
        let liesAtTop = placement.y < 0.5
        let (behind, foremost) = slots.partitioned { $0.key == front?.slot }
        let stacked = chain(behind, foremost).enumerated().map { place, slot in Slot(id: slot.key, depth: slots.count - 1 - place, cards: slot.value) }
        let shown: [Slot] = arrangement.placesNewestFirst(at: placement) ? stacked.reversed() : stacked
        let lanes = OrderedDictionary(grouping: cards, by: \.lane.id).values.compactMap(\.last?.lane)
        let held = HeldBackCards(controller: controller, lanes: lanes.filter { $0.expandedCapacity != nil }, isBlocked: cards.allSatisfy(\.isBlocked))

        VStack(alignment: placement.alignment.horizontal, spacing: theme.spacing.xs) {
            liesAtTop ? nil : held
            layout { ForEach(shown) { slot in stack(slot, foldedIn: isFolded ? arrangement.deck : nil) } }.onHoverIntent(dwell: HoverDwell(exitDelay: arrangement.deck?.foldDelay ?? .zero)) {
                isInside in isHovered = isInside
            }.focused($holdsFocus)
            liesAtTop ? held : nil
        }.motionAnimation(arrangement.deck?.foldTiming ?? .snappy, value: isFolded).onChange(of: !isFolded && arrangement.deck != nil ? front?.id : nil, initial: true) { previous, next in
            (next ?? front?.id ?? previous).map { controller.send(.unfolded($0, next != nil)) }
        }
    }

    private func stack(_ slot: Slot, foldedIn deck: Overlay.Deck?) -> some View {
        SlotLayout {
            ForEach(slot.cards) { card in
                controller.presentation(card.id).map { presentation in OverlayCard(controller: controller, card: card, presentation: presentation, focusStack: focusStack, takesKeys: takesKeys) }
                    .transaction { transaction in
                        switch transaction.overlayAnimations[card.id] {
                        case let animation?:
                            transaction.animation = animation
                            transaction.disablesAnimations = transaction.disablesAnimations || animation == nil
                        case nil: ()
                        }
                    }.zIndex(card.isLeaving && card.handoff == .fadeOut ? 1 : 0).layoutValue(key: LeavingCard.self, value: card.isLeaving)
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
                    controller.send(.expand(lane.id))
                } label: {
                    Text("\(count) more", bundle: .module).font(theme.typography.caption).monospacedDigit()
                }.disabled(isBlocked || lane.capacity >= lane.expandedCapacity ?? 0).transition(.opacity)
            }
        }
    }
}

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

private struct LeavingCard: LayoutValueKey { static let defaultValue = false }

struct FittedLayout: Layout {
    let maxWidth: Extent?
    let maxHeight: Extent?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let ideal = maxWidth == .content || maxHeight == .content ? subviews.first?.sizeThatFits(.unspecified) : nil
        let bounded = ProposedViewSize(width: limited(proposal.width, to: maxWidth, content: ideal?.width), height: limited(proposal.height, to: maxHeight, content: ideal?.height))
        return subviews.first?.sizeThatFits(bounded) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { $0.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }

    private func limited(_ room: CGFloat?, to limit: Extent?, content: CGFloat?) -> CGFloat? {
        switch limit {
        case .points(let length)?: min(length, room ?? length)
        case .fraction?, .content?: room.flatMap { room in limit?.resolve(in: room, content: content) } ?? room
        case nil: room
        }
    }
}

// --- [BACKDROPS]

private struct OverlayBackdrop: View {
    let controller: OverlayController
    let backdrop: OverlayController.Backdrop

    var body: some View {
        let style = backdrop.style
        ZStack {
            Rectangle().fill(.theme(style.role).opacity(style.opacity)).background { Color.clear.surface(style.surface, in: Rectangle(), elevation: style.elevation) }.opacity(
                controller.presentation(backdrop.id)?.backdropOpacity ?? 1
            ).id(style).transition(.opacity).allowsHitTesting(false)
            Color.clear.contentShape(.rect).gesture(TapGesture().onEnded { controller.send(.dismiss(backdrop.id, .backdrop, animated: true)) }, isEnabled: style.dismissesOnTap).gesture(
                WindowDragGesture(), isEnabled: style.allowsWindowDrag
            ).allowsWindowActivationEvents().allowsHitTesting(backdrop.takesClicks)
        }.ignoresSafeArea().accessibilityHidden(true)
    }
}

// --- [CARDS]

private struct OverlayCard: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.commandCenter) private var commands

    @AccessibilityFocusState(for: .voiceOver) private var hasVoiceOver: Bool

    let controller: OverlayController
    let card: OverlayController.Card
    let presentation: Overlay.Presentation
    let focusStack: FocusRestoreStack
    let takesKeys: Bool

    var body: some View {
        let overlay = presentation.overlay
        let isModal = overlay.interaction.isModal
        let isExposed = presentation.exposure.isVisible
        let isInteractive = overlay.interaction.acceptsInput && presentation.exposure.acceptsInput
        let isFront = isInteractive && isModal && (card.panel != nil || controller.modal == card.id)
        let own = overlay.transition.map { motionPolicy == .system ? $0() : motionPolicy == .reduced ? AnyTransition(OpacityTransition()) : AnyTransition(IdentityTransition()) } ?? .identity
        let transition = card.isLeaving ? AnyTransition.identity : card.handoff?.transition(insteadOf: own) ?? own

        let body = OverlayBody(presentation: presentation, isInteractive: isInteractive)
        Group {
            if isModal {
                body.background { Color.clear.contentShape(.rect).onTapGesture {}.accessibilityHidden(true) }.focusTrap(isActive: isFront && takesKeys, restoreStack: focusStack) { [commands] in
                    commands?.mayRestoreWindowFocus ?? true
                }
            } else {
                body
            }
        }.accessibilityElement(children: .contain).accessibilityAddTraits(isModal ? .isModal : []).accessibilityFocused($hasVoiceOver).accessibilityAction(.escape) { controller.escape(card.id) }
            .disabled(!isInteractive).allowsHitTesting(isInteractive).accessibilityHidden(!isExposed).onHoverIntent { controller.send(.hovered(card.id, $0 && isInteractive)) }.onChange(
                of: isFront, initial: true
            ) { _, front in hasVoiceOver = front }.onGeometryChange(for: CGRect.self) { [isInPanel = card.panel != nil] proxy in
                isInPanel ? proxy.frame(in: .global) : proxy.frame(in: .named(OverlaySpace.canvas))
            } action: { frame in
                controller.place(card.id, at: frame)
            }.opacity(card.isLeaving && card.handoff?.fadesLeavingCard == true ? 0 : 1).transition(transition).environment(\.overlayPresentation, presentation)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var overlayFocusStack: FocusRestoreStack? }
extension Transaction { @Entry var overlayAnimations: [Overlay.Presentation.ID: Animation?] = [:] }
