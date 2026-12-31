internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private struct BoundCard<Item, Card: View> {
    let onEnd: (@MainActor (Overlay.EndReason) -> Void)?
    let content: @MainActor (Binding<Item>) -> Card
}

@MainActor @Observable private final class BoundOverlay {
    @MainActor final class Claim {
        let parent: Overlay.Presentation.ID?
        weak var presentation: Overlay.Presentation?
        var end: @MainActor (Overlay.EndReason, Bool) -> Bool
        weak var owner: BoundOverlay?
        var ownsItem: Bool { owner?.claim === self }

        init(owner: BoundOverlay, parent: Overlay.Presentation.ID?, end: @escaping @MainActor (Overlay.EndReason, Bool) -> Bool) { (self.owner, self.parent, self.end) = (owner, parent, end) }

        func finish(_ reason: Overlay.EndReason) {
            switch owner {
            case let owner? where owner.claim === self:
                owner.claim = nil
                let repeats = end(reason, true)
                switch owner.claim {
                case nil where repeats: owner.endings += 1
                default: ()
                }
            default: _ = end(reason, false)
            }
        }
    }

    private(set) var endings = 0
    @ObservationIgnored var animated = true
    @ObservationIgnored private var claim: Claim?

    isolated deinit { withdraw(animated: false) }

    func present<Card: View>(
        _ overlay: Overlay, in controller: OverlayController, from origin: Overlay.Presentation?, end: @escaping @MainActor (Overlay.EndReason, Bool) -> Bool,
        content: @escaping @MainActor (Claim) -> Card
    ) {
        let next = Claim(owner: self, parent: controller.parent(origin), end: end)
        let previous = exchange(&claim, with: next)
        let card = previous?.presentation
        let replaces = card?.controller === controller && previous?.parent == next.parent && card?.overlay.lane.id == overlay.lane.id && card?.phase.endReason == nil
        (replaces ? nil : card)?.withdraw(animated: animated)
        next.presentation = controller.present(overlay, replacing: replaces ? card : nil, from: origin, animated: animated, onEnd: next.finish, content: { content(next) })
    }

    func update<Card: View>(end: @escaping @MainActor (Overlay.EndReason, Bool) -> Bool, content: @escaping @MainActor (Claim) -> Card) {
        claim?.end = end
        claim.map { claim in claim.presentation?.content.update { content(claim) } }
    }

    func withdraw(animated: Bool) { claim.take()?.presentation?.withdraw(animated: animated) }
}

private struct OverlayBinding<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    private struct Intent: Equatable {
        let id: ID?
        let controller: ObjectIdentifier?
        let parent: Overlay.Presentation.ID?
        let lane: Overlay.Lane.ID
        let endings: Int
    }

    private struct Update: Equatable {
        let intent: Intent
        let card: Reference<BoundCard<Item, Card>>
    }

    @Environment(OverlayController.self) private var enclosing: OverlayController?
    @Environment(\.overlayPresentation) private var origin

    @State private var bound = BoundOverlay()

    let overlay: Overlay
    let controller: OverlayController?
    @Binding var item: Item?
    let identify: @MainActor (Item) -> ID
    let card: Reference<BoundCard<Item, Card>>

    func body(content source: Content) -> some View {
        let target = controller ?? enclosing
        let intent = Intent(id: item.map(identify), controller: target.map(ObjectIdentifier.init), parent: target?.parent(origin), lane: overlay.lane.id, endings: bound.endings)
        source.transaction(value: intent) { [bound] transaction in bound.animated = !transaction.disablesAnimations }.onChange(of: Update(intent: intent, card: card), initial: true) {
            previous, next in synchronize(target, refresh: previous.intent == next.intent && previous.card !== next.card)
        }.onDisappear { bound.withdraw(animated: false) }
    }

    private func synchronize(_ target: OverlayController?, refresh: Bool) {
        switch (item, target) {
        case (let last?, let target?):
            let binding = $item
            let matches = { @MainActor @Sendable [identify] in binding.wrappedValue.flatMap { identify($0) == identify(last) ? $0 : nil } }
            let end = { @MainActor [card] (reason: Overlay.EndReason, owns: Bool) in
                let clears = owns && reason != .ownerReleased && matches() != nil
                (clears ? binding : nil)?.wrappedValue = nil
                let cleared = clears && binding.wrappedValue == nil
                card.value.onEnd?(reason)
                return cleared && matches() != nil
            }
            let content = { @MainActor [card] (claim: BoundOverlay.Claim) in
                card.value.content(
                    Binding(
                        get: { @MainActor in claim.ownsItem ? matches() ?? last : last },
                        set: { @MainActor value, transaction in (claim.ownsItem && matches() != nil ? binding : nil)?.transaction(transaction).wrappedValue = value }))
            }
            switch target {
            case _ where refresh: bound.update(end: end, content: content)
            default: bound.present(overlay, in: target, from: origin, end: end, content: content)
            }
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
