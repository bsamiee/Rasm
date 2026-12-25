public import CasePaths
internal import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable private final class BoundOverlay {
    private(set) var endings = 0
    @ObservationIgnored var animated = true
    @ObservationIgnored private var presentation: Overlay.Presentation?

    isolated deinit { withdraw(animated: false) }

    func present<Card: View>(
        _ overlay: Overlay, in controller: OverlayController, from origin: Overlay.Presentation?, end: @escaping @MainActor (Overlay.EndReason) -> Bool, content: @escaping @MainActor () -> Card
    ) {
        let previous = presentation.take()
        switch previous {
        case let shown? where shown.controller !== controller: shown.withdraw(animated: animated)
        case .some, nil: break
        }
        let replaced = previous.flatMap { $0.controller === controller && $0.phase.endReason == nil ? $0 : nil }
        let next = controller.present(
            overlay, replacing: replaced, from: origin, animated: animated,
            onEnd: { [weak self] reason in
                switch self?.presentation {
                case let shown? where shown.phase.endReason != nil:
                    self?.presentation = nil
                    self?.endings += end(reason) ? 1 : 0
                case .some, nil: break
                }
            }, content: content)
        switch next.phase.endReason {
        case let reason?: _ = end(reason)
        case nil: presentation = next
        }
    }

    func update<Card: View>(_ content: @escaping @MainActor () -> Card) { presentation?.update(content) }

    func withdraw(animated: Bool) { presentation.take()?.withdraw(animated: animated) }
}

private struct OverlayBinding<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    private struct Intent: Equatable {
        let id: ID?
        let controller: ObjectIdentifier?
        let origin: UUID?
        let endings: Int
    }

    private struct EveryPass: Equatable { static func == (_: Self, _: Self) -> Bool { false } }

    @Environment(OverlayController.self) private var enclosing: OverlayController?
    @Environment(\.overlayPresentation) private var origin
    @State private var bound = BoundOverlay()

    let overlay: Overlay
    let controller: OverlayController?
    @Binding var item: Item?
    let identify: @MainActor (Item) -> ID
    let onEnd: (@MainActor (Overlay.EndReason) -> Void)?
    let content: @MainActor (Item) -> Card

    func body(content source: Content) -> some View {
        let target = controller ?? enclosing
        let intent = Intent(id: item.map(identify), controller: target.map(ObjectIdentifier.init), origin: target?.parent(origin), endings: bound.endings)
        source.transaction(value: intent) { [bound] transaction in bound.animated = !transaction.disablesAnimations }.onChange(of: intent) { synchronize(target) }.onChange(of: EveryPass()) {
            item.map { shown in bound.update { content(shown) } }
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
                    onEnd?(reason)
                    return isCleared
                }
            ) { content(shown) }
        case (nil, _), (_, nil): bound.withdraw(animated: bound.animated)
        }
    }

    private func clear(_ id: ID) -> Bool {
        (item.map(identify) == id ? $item : nil)?.wrappedValue = nil
        return item == nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func overlay<Card: View>(
        _ overlay: Overlay, isPresented: Binding<Bool>, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Card
    ) -> some View {
        let shown = Binding<Bool?>(get: { isPresented.wrappedValue ? true : nil }, set: { isPresented.wrappedValue = $0 ?? false })
        return modifier(OverlayBinding(overlay: overlay, controller: controller, item: shown, identify: { $0 }, onEnd: onEnd) { _ in content() })
    }

    public func overlay<Item: Identifiable & Sendable, Card: View>(
        _ overlay: Overlay, item: Binding<Item?>, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping @MainActor (Item) -> Card
    ) -> some View { modifier(OverlayBinding(overlay: overlay, controller: controller, item: item, identify: \.id, onEnd: onEnd, content: content)) }

    public func overlay<Enum: CasePathable & Sendable, Case: Identifiable & Sendable, Card: View>(
        _ overlay: Overlay, item: Binding<Enum?>, case path: CaseKeyPath<Enum, Case>, in controller: OverlayController? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping @MainActor (Case) -> Card
    ) -> some View {
        let shown = Binding<Case?>(
            get: { item.wrappedValue?[case: path] }, set: { next in item.wrappedValue = next.map { path($0) } ?? (item.wrappedValue?[case: path] == nil ? item.wrappedValue : nil) })
        return self.overlay(overlay, item: shown, in: controller, onEnd: onEnd, content: content)
    }
}
