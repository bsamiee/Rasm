internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private struct BoundCard<Item, Card: View> {
    let onEnd: (@MainActor (Overlay.EndReason) -> Void)?
    let content: @MainActor (Binding<Item>) -> Card
}

@MainActor @Observable private final class BoundOverlay<Item: Sendable> {
    @MainActor final class Registration {
        let parent: Overlay.Presentation.ID?
        weak var presentation: Overlay.Presentation?
        var end: @MainActor (Overlay.EndReason, Bool) -> Bool
        weak var owner: BoundOverlay?
        var item: Binding<Item?>?

        init(owner: BoundOverlay, parent: Overlay.Presentation.ID?, end: @escaping @MainActor (Overlay.EndReason, Bool) -> Bool) { (self.owner, self.parent, self.end) = (owner, parent, end) }

        func finish(_ reason: Overlay.EndReason) {
            item = nil
            switch owner {
            case let owner? where owner.registration === self:
                owner.registration = nil
                let repeats = end(reason, true)
                owner.endings += repeats && owner.registration == nil ? 1 : 0
            case .some, nil: _ = end(reason, false)
            }
        }
    }

    private(set) var endings = 0
    @ObservationIgnored var animated = true
    @ObservationIgnored private var registration: Registration?

    isolated deinit { withdraw(animated: false) }

    func synchronize<Card: View>(
        _ overlay: Overlay, in controller: OverlayController, from origin: Overlay.Presentation?, item: Binding<Item?>, refresh: Bool, end: @escaping @MainActor (Overlay.EndReason, Bool) -> Bool,
        content: @escaping @MainActor (Registration) -> Card
    ) {
        switch registration {
        case let current? where refresh:
            current.item = item
            current.end = end
            current.presentation?.update { content(current) }
        case let previous:
            let next = Registration(owner: self, parent: controller.parent(origin), end: end)
            previous?.item = nil
            next.item = item
            registration = next
            let card = previous?.presentation
            let replaces = card?.controller === controller && previous?.parent == next.parent && card?.overlay.queue.id == overlay.queue.id && card?.phase.endReason == nil
            let (replaced, withdrawn): (Overlay.Presentation?, Overlay.Presentation?) = replaces ? (card, nil) : (nil, card)
            withdrawn?.withdraw(animated: animated)
            next.presentation = controller.present(overlay, replacing: replaced, from: origin, animated: animated, onEnd: next.finish, content: { content(next) })
        }
    }

    func withdraw(animated: Bool) {
        let old = registration.take()
        old?.item = nil
        old?.presentation?.withdraw(animated: animated)
    }
}

private struct OverlayBinding<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    private struct Intent: Equatable {
        let id: ID?
        let controller: ObjectIdentifier?
        let parent: Overlay.Presentation.ID?
        let queue: Overlay.Queue
        let placement: Overlay.Placement
        let endings: Int
    }

    private struct Update: Equatable {
        let intent: Intent
        let card: Reference<BoundCard<Item, Card>>
    }

    @Environment(OverlayController.self) private var enclosing: OverlayController?
    @Environment(\.overlayPresentation) private var origin

    @State private var bound = BoundOverlay<Item>()

    let overlay: Overlay
    let controller: OverlayController?
    @Binding var item: Item?
    let identify: @MainActor (Item) -> ID
    let card: Reference<BoundCard<Item, Card>>

    func body(content source: Content) -> some View {
        let target = controller ?? enclosing
        let intent = Intent(
            id: item.map(identify), controller: target.map(ObjectIdentifier.init), parent: target?.parent(origin), queue: overlay.queue, placement: overlay.placement, endings: bound.endings)
        source.transaction(value: intent) { [bound] transaction in bound.animated = !transaction.disablesAnimations }.onChange(of: Update(intent: intent, card: card), initial: true) {
            previous, next in synchronize(target, refresh: previous.intent == next.intent && previous.card !== next.card)
        }.onDisappear { bound.withdraw(animated: false) }
    }

    private func synchronize(_ target: OverlayController?, refresh: Bool) {
        switch (item, target) {
        case (let last?, let target?):
            let binding = $item
            let matching = { @MainActor @Sendable [identify] (source: Binding<Item?>?) in source.flatMap { source in source.wrappedValue.flatMap { identify($0) == identify(last) ? source : nil } } }
            let end = { @MainActor [card] (reason: Overlay.EndReason, owns: Bool) in
                let retiring = matching(owns && reason != .ownerReleased ? binding : nil)
                retiring?.wrappedValue = nil
                let cleared = retiring != nil && binding.wrappedValue == nil
                card.value.onEnd?(reason)
                return cleared && matching(binding) != nil
            }
            let content = { @MainActor [card] (registration: BoundOverlay<Item>.Registration) in
                let projected = Binding<Item>(
                    get: { @MainActor in matching(registration.item)?.wrappedValue ?? last },
                    set: { @MainActor value, transaction in matching(registration.item)?.transaction(transaction).wrappedValue = value })
                return card.value.content(projected)
            }
            bound.synchronize(overlay, in: target, from: origin, item: binding, refresh: refresh, end: end, content: content)
        case (nil, _), (_, nil): bound.withdraw(animated: bound.animated)
        }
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
        @ContentBuilder content: @escaping @MainActor (Binding<Item>) -> Card
    ) -> some View { self.overlay(overlay, item: item, id: \.id, in: controller, onEnd: onEnd, content: content) }

    public func overlay<Item: Sendable, ID: Hashable, Card: View>(
        _ overlay: Overlay, item: Binding<Item?>, id: @escaping @MainActor (Item) -> ID, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping @MainActor (Binding<Item>) -> Card
    ) -> some View {
        modifier(OverlayBinding(overlay: overlay, controller: controller, item: item, identify: id, card: Reference(BoundCard(onEnd: onEnd, content: content)))).modifier(
            OverlayRoot(controller: controller))
    }
}
