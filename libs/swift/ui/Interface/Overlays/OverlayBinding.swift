internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct BoundCard<Item, Card: View> {
    let onEnd: (@MainActor (Overlay.EndReason) -> Void)?
    let content: (Binding<Item>) -> Card
}

@MainActor @Observable private final class BoundOverlay {
    private(set) var endings = 0

    @ObservationIgnored var animated = true
    @ObservationIgnored private var submission: (id: UUID, presentation: Overlay.Presentation?)?

    isolated deinit { withdraw(animated: false) }

    func present<Card: View>(
        _ overlay: Overlay, in controller: OverlayController, from origin: Overlay.Presentation?, end: @escaping @MainActor (Overlay.EndReason) -> Bool, content: @escaping @MainActor () -> Card
    ) {
        let (id, previous) = (UUID(), submission?.presentation)
        submission = (id, nil)
        let isKept = previous?.controller === controller
        previous.flatMap { isKept ? nil : $0 }?.withdraw(animated: animated)
        let next = controller.present(
            overlay, replacing: isKept && previous?.phase.endReason == nil ? previous : nil, from: origin, animated: animated, onEnd: { [weak self] reason in self?.finish(id, reason, end) },
            content: content)
        submission = submission?.id == id ? (id, next) : submission
    }

    func update<Card: View>(_ content: @escaping @MainActor () -> Card) { submission?.presentation?.update(content) }

    func withdraw(animated: Bool) { submission.take()?.presentation?.withdraw(animated: animated) }

    private func finish(_ id: UUID, _ reason: Overlay.EndReason, _ end: @MainActor (Overlay.EndReason) -> Bool) {
        switch submission {
        case let current? where current.id == id:
            submission = nil
            endings += end(reason) ? 1 : 0
        case .some, nil: ()
        }
    }
}

private struct OverlayBinding<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    private struct Intent: Equatable {
        let id: ID?
        let controller: ObjectIdentifier?
        let origin: Overlay.Presentation.ID?
        let lane: Overlay.Lane.ID
        let endings: Int
    }

    @Environment(OverlayController.self) private var enclosing: OverlayController?
    @Environment(\.overlayPresentation) private var origin

    @State private var bound = BoundOverlay()
    @State private var current: Reference<BoundCard<Item, Card>>?

    let overlay: Overlay
    let controller: OverlayController?

    @Binding var item: Item?

    let identify: @MainActor (Item) -> ID
    let card: Reference<BoundCard<Item, Card>>

    func body(content source: Content) -> some View {
        let target = controller ?? enclosing
        let intent = Intent(id: item.map(identify), controller: target.map(ObjectIdentifier.init), origin: target?.parent(origin), lane: overlay.lane.id, endings: bound.endings)
        source.transaction(value: intent) { [bound] transaction in bound.animated = !transaction.disablesAnimations }.onChange(of: intent) { synchronize(target) }.onChange(of: card, initial: true) {
            current = card
            switch item {
            case let shown?: bound.update { card.value.content(standing(shown)) }
            case nil: ()
            }
        }.onAppear { synchronize(target) }.onDisappear { bound.withdraw(animated: false) }
    }

    private func synchronize(_ target: OverlayController?) {
        switch (item, target) {
        case (let shown?, let target?):
            let id = identify(shown)
            bound.present(
                overlay, in: target, from: origin,
                end: { reason in
                    let isCleared = reason != .ownerReleased && clear(id)
                    (current ?? card).value.onEnd?(reason)
                    return isCleared
                }, content: { card.value.content(standing(shown)) })
        case (nil, _), (_, nil): bound.withdraw(animated: bound.animated)
        }
    }

    private func standing(_ last: Item) -> Binding<Item> {
        let current: @MainActor @Sendable () -> Item? = { item.flatMap { identify($0) == identify(last) ? $0 : nil } }
        return Binding(
            get: { @MainActor in current() ?? last },
            set: { @MainActor next, transaction in
                switch current() {
                case .some: $item.transaction(transaction).wrappedValue = next
                case nil: ()
                }
            })
    }

    private func clear(_ id: ID) -> Bool {
        switch item.map(identify) {
        case id: item = nil
        default: ()
        }
        return item == nil
    }
}

private struct OverlayRoot: ViewModifier {
    @Environment(OverlayController.self) private var enclosing: OverlayController?

    let controller: OverlayController?

    func body(content: Content) -> some View {
        switch controller ?? enclosing {
        case .some: content
        case nil: WindowRoot { content }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Bool {
    fileprivate var presented: Bool? {
        get { self ? true : nil }
        set { self = newValue ?? false }
    }
}

extension View {
    public func overlay<Card: View>(
        _ overlay: Overlay, isPresented: Binding<Bool>, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Card
    ) -> some View { self.overlay(overlay, item: isPresented.presented, id: { shown in shown }, in: controller, onEnd: onEnd, content: { _ in content() }) }

    public func overlay<Item: Identifiable & Sendable, Card: View>(
        _ overlay: Overlay, item: Binding<Item?>, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping (Binding<Item>) -> Card
    ) -> some View { self.overlay(overlay, item: item, id: \.id, in: controller, onEnd: onEnd, content: content) }

    public func overlay<Item: Sendable, ID: Hashable, Card: View>(
        _ overlay: Overlay, item: Binding<Item?>, id: @escaping @MainActor (Item) -> ID, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping (Binding<Item>) -> Card
    ) -> some View {
        modifier(OverlayBinding(overlay: overlay, controller: controller, item: item, identify: id, card: Reference(BoundCard(onEnd: onEnd, content: content)))).modifier(
            OverlayRoot(controller: controller))
    }
}
