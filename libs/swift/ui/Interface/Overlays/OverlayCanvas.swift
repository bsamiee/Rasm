internal import Algorithms
internal import AppKit
public import Foundation
internal import OrderedCollections
public import SwiftUI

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
    @MainActor private final class Registration {
        private var held: (page: NavigationPage, id: UUID)?

        isolated deinit { move(to: nil, in: nil) }

        func move(to page: NavigationPage?, in attachment: WindowAttachment?) {
            held?.page.releaseWindow(held?.id)
            held = page.flatMap { page in attachment.flatMap(page.registerWindow).map { (page, $0) } }
        }
    }

    private struct Site: Equatable {
        let page: ObjectIdentifier
        let attachment: UUID?
    }

    @Environment(WindowAttachment.self) private var attachment: WindowAttachment?

    @State private var registration = Registration()

    let page: NavigationPage

    func body(content: Content) -> some View {
        content.environment(\.navigationPage, page).onChange(of: Site(page: ObjectIdentifier(page), attachment: attachment?.id), initial: true) { registration.move(to: page, in: attachment) }
            .onDisappear { registration.move(to: nil, in: nil) }
    }
}

@MainActor private final class OverlayInstallation {
    private(set) var token = UUID()
    private weak var controller: OverlayController?
    private var attachmentID: UUID?

    isolated deinit { controller?.mount(nil, exposure: .hidden, from: token) }

    func mount(_ next: OverlayController, in attachment: WindowAttachment?, exposure: OverlaySchedule.Exposure) {
        defer { next.mount(attachment?.window, exposure: exposure, from: token) }
        switch controller {
        case let current? where current === next && attachmentID == attachment?.id: return
        case let previous:
            previous?.mount(nil, exposure: .hidden, from: token)
            (controller, attachmentID, token) = (next, attachment?.id, UUID())
        }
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
        let isVisible = window != nil && windowObserver?.visibility.isEffectivelyVisible == true
        let input = isEnabled && isVisible ? windowObserver?.admission(in: scenePhase) ?? .inactive : .inactive
        let activity = renderActivity.merged(with: window == nil || isVisible ? .active : .paused)
        let exposure: OverlaySchedule.Exposure = isVisible ? .visible(acceptsInput: input != .inactive, activity: activity) : .hidden
        let mount = OverlayMount(attachment: attachment?.id, exposure: exposure, controller: ObjectIdentifier(controller), isAvailable: controller.canMount(from: installation.token))
        let tracker = window.map(FocusModalityTracker.for)
        let isSameWindow = tracker != nil && tracker === inheritedInputTracker
        let focusStack = commands.windowFocusStack ?? (isSameWindow ? inheritedFocusStack : nil) ?? focusStack
        let hasModal = controller.modal != nil
        let takesKeys = input == .keyboard && commands.ownsWindowInput

        content.disabled(hasModal).allowsHitTesting(!hasModal).accessibilityHidden(hasModal).overlayPreferenceValue(OverlayBarKey.self) { marks in
            GeometryReader { proxy in
                let isMirrored = layoutDirection == .rightToLeft
                let bars = marks.map { mark in
                    let frame = proxy[mark.bounds]
                    let mirrored = isMirrored ? frame.offsetBy(dx: proxy.size.width - frame.maxX - frame.minX, dy: 0) : frame
                    return OverlayBar(frame: mirrored, edges: mark.edges, spacing: mark.spacing)
                }
                OverlayCanvas(controller: controller, bars: bars, focusStack: focusStack, takesKeys: takesKeys)
            }
        }.windowCommandScope(commands, admission: commandScopeDepth != nil ? input : .inactive, parent: isSameWindow ? inheritedCommands : nil, context: isSameWindow ? enclosing : nil).commandPalette(
            using: controller, commands: commands
        ).environment(controller).modifier(WindowPage(page: page ?? ownPage)).environment(\.hoverSession, hoverSession).environment(\.overlayFocusStack, focusStack).environment(
            \.windowFocusModality, tracker?.modality ?? .pointer
        ).environment(\.windowInputTracker, tracker).environment(\.renderActivity, activity).captureWindowScope(controller.scope).observingSystemColors().onExitCommand(
            perform: takesKeys && controller.consumesEscape ? { _ = controller.routeEscape() } : nil
        ).onChange(of: takesKeys) { controller.disarmEscape() }.onChange(of: mount, initial: true) { installation.mount(controller, in: attachment, exposure: exposure) }.onDisappear {
            installation.withdraw()
        }
    }
}

private struct OverlayMount: Equatable {
    let attachment: UUID?
    let exposure: OverlaySchedule.Exposure
    let controller: ObjectIdentifier
    let isAvailable: Bool
}

extension WindowObserver {
    fileprivate func admission(in phase: ScenePhase) -> WindowCommandAdmission {
        window.map { window in
            let panel = (window as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
            let keys = self.isKey && (panel || self.isActiveApplication)
            let pointer = panel || self.isActiveApplication && phase == .active && !window.canBecomeKey
            return keys ? .keyboard : pointer && !window.ignoresMouseEvents ? .pointer : .inactive
        } ?? .inactive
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
        let groups = OrderedDictionary(grouping: controller.cards) { OverlayGroup(level: $0.queue.level, placement: $0.placement) }
        ZStack {
            controller.backdrop.map { backdrop in OverlayBackdrop(controller: controller, backdrop: backdrop).zIndex(Double(Overlay.Level.backdrop.rawValue) - 0.5).transition(.opacity) }
            ForEach(groups.elements, id: \.key) { group, cards in
                Placed(placement: group.placement, bars: bars, gap: theme.spacing.sm) {
                    OverlayStack(controller: controller, placement: group.placement, cards: cards, focusStack: focusStack, takesKeys: takesKeys)
                }.zIndex(Double(group.level.rawValue))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).windowAnchor(controller.canvas.follow).coordinateSpace(.named(OverlaySpace.canvas))
    }
}

private struct OverlayGroup: Hashable {
    let level: Overlay.Level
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
            subview.place(at: room.point(at: placement), anchor: placement, proposal: ProposedViewSize(room.size))
        }
    }
}

struct OverlayStack: View {
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.overlayReadingTechnologies) private var reading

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
        let arrangement = front?.queue.arrangement ?? cards.last?.queue.arrangement ?? .column()
        let isFolded = arrangement.collapsedStack != nil && !isHovered && !holdsFocus && reading.isEmpty
        let layout = arrangement.layout(at: placement, isFolded: isFolded)
        let anchor = arrangement.foldAnchor(at: placement)
        let liesAtTop = placement.y < 0.5
        let (behind, foremost) = slots.partitioned { $0.key == front?.slot }
        let newestFirst = isFolded || arrangement.placesNewestFirst(at: placement)
        let shown = newestFirst ? Array(chain(foremost, behind.reversed())) : behind + foremost
        let queues = OrderedDictionary(grouping: cards, by: \.queue.id).values.compactMap(\.last?.queue)
        let held = backlog(queues.filter { $0.expandedCapacity != nil }, blocked: cards.allSatisfy(\.isBlocked))

        VStack(alignment: placement.alignment.horizontal, spacing: theme.spacing.xs) {
            liesAtTop ? nil : held
            layout {
                ForEach(shown.enumerated(), id: \.element.key) { index, slot in
                    stack(slot.value, depth: newestFirst ? index : shown.count - 1 - index, front: front?.id, foldedIn: isFolded ? arrangement.collapsedStack : nil, anchor: anchor)
                }
            }.onHoverIntent(dwell: HoverDwell(exitDelay: arrangement.collapsedStack?.foldDelay ?? .zero)) { isHovered = $0 }.focused($holdsFocus)
            liesAtTop ? held : nil
        }.motionAnimation(arrangement.collapsedStack?.foldTiming ?? .snappy, value: isFolded).onChange(of: !isFolded && arrangement.collapsedStack != nil ? front?.id : nil, initial: true) {
            previous, next in
            switch (previous, next) {
            case (_, let id?): controller.send(.unfolded(id, true))
            case (let id?, nil): controller.send(.unfolded(front?.id ?? id, false))
            case (nil, nil): return
            }
        }
    }

    private func stack(_ cards: [OverlayController.Card], depth: Int, front: Overlay.Presentation.ID?, foldedIn collapsedStack: Overlay.CollapsedStack?, anchor: UnitPoint) -> some View {
        SlotLayout {
            ForEach(cards) { card in
                let isFront = (card.panel == nil ? controller.modal : front) == card.id
                controller.presentation(card.id).map { presentation in body(for: card, presentation: presentation, isFront: isFront) }.transaction { transaction in
                    transaction.applyOverlayAnimation(for: card.id)
                }.zIndex(card.isLeaving && card.replacementTransition == .fadeOut ? 1 : 0).layoutValue(key: LeavingCard.self, value: card.isLeaving)
            }
        }.scaleEffect(collapsedStack?.scale(at: depth) ?? 1, anchor: anchor).opacity(collapsedStack?.shows(depth) == false ? 0 : 1).zIndex(-Double(depth))
    }

    private func body(for card: OverlayController.Card, presentation: Overlay.Presentation, isFront: Bool) -> some View {
        let own: any Transition =
            presentation.overlay.transition.map { transition in motionPolicy.transition(transition(), reduced: OpacityTransition(), disabled: IdentityTransition()) } ?? IdentityTransition()
        let transition: any Transition = card.isLeaving ? IdentityTransition() : card.replacementTransition?.transition(insteadOf: own) ?? own
        return OverlayBody(presentation: presentation, focus: (focusStack, isFront, takesKeys)).onGeometryChange(for: CGRect.self) { [isInPanel = card.panel != nil] proxy in
            isInPanel ? proxy.frame(in: .global) : proxy.frame(in: .named(OverlaySpace.canvas))
        } action: { frame in
            controller.place(card.id, at: frame)
        }.opacity(card.isLeaving && card.replacementTransition?.descriptor.fadesLeavingCard == true ? 0 : 1).transition(AnyTransition(transition)).environment(\.overlayPresentation, presentation)
    }

    private func backlog(_ queues: [Overlay.Queue], blocked: Bool) -> some View {
        ForEach(queues) { queue in
            controller.heldBack[queue.id].map { count in
                Button {
                    controller.send(.expand(queue.id))
                } label: {
                    Text("\(count) more", bundle: .module).textRole(.caption).monospacedDigit()
                }.disabled(blocked || queue.capacity >= queue.expandedCapacity ?? 0).transition(.opacity)
            }
        }
    }
}

private struct SlotLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let leaving = subviews.allSatisfy { $0[LeavingCard.self] }
        return subviews.lazy.filter { leaving || !$0[LeavingCard.self] }.map { $0.sizeThatFits(proposal) }.reduce(.zero) { size, next in
            CGSize(width: max(size.width, next.width), height: max(size.height, next.height))
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { $0.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: proposal) }
    }
}

private struct LeavingCard: LayoutValueKey { static let defaultValue = false }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var overlayFocusStack: FocusRestoreStack? }
extension Transaction {
    @Entry var overlayAnimations: [Overlay.Presentation.ID: Animation?] = [:]

    fileprivate mutating func applyOverlayAnimation(for id: Overlay.Presentation.ID) {
        let assigned = overlayAnimations[id]
        animation = assigned ?? animation
        disablesAnimations = disablesAnimations || assigned.map { $0 == nil } == true
    }
}
