public import CasePaths
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class BoundOverlay {
    private var presentation: Overlay.Presentation?
    private var ending: Task<Void, Never>?

    isolated deinit { withdraw(animated: false) }

    func present<Card: View>(
        _ overlay: Overlay, in controller: OverlayController, from origin: Overlay.Presentation?, animated: Bool, clear: @escaping @MainActor () -> Void, content: @escaping @MainActor () -> Card
    ) {
        ending?.cancel()
        switch presentation {
        case let previous? where previous.controller === controller && (previous.phase.isLive || previous.phase == .queued): break
        case .some, nil: withdraw(animated: animated)
        }
        let next = controller.present(overlay, replacing: presentation, from: origin, animated: animated, content: content)
        presentation = next
        ending = Task { [weak self] in
            switch (await next.ended(), self?.presentation == next) {
            case (.ownerReleased, _), (nil, _), (_, false): break
            case (.some, true):
                self?.presentation = nil
                clear()
            }
        }
    }

    func update<Card: View>(_ content: @escaping @MainActor () -> Card) { presentation?.update(content) }

    func withdraw(animated: Bool) {
        ending.take()?.cancel()
        presentation.take()?.withdraw(animated: animated)
    }
}

private struct OverlayBinding<Item: Sendable, ID: Hashable, Card: View>: ViewModifier {
    private struct Intent: Equatable {
        let id: ID?
        let controller: ObjectIdentifier?
        let origin: UUID?
    }

    private struct EveryPass: Equatable { static func == (_: Self, _: Self) -> Bool { false } }

    @Environment(OverlayController.self) private var enclosing: OverlayController?
    @Environment(\.overlayPresentation) private var origin
    @State private var bound = BoundOverlay()

    let overlay: Overlay
    let controller: OverlayController?
    @Binding var item: Item?
    let identify: @MainActor (Item) -> ID
    let content: @MainActor (Item) -> Card

    func body(content source: Content) -> some View {
        let target = controller ?? enclosing
        let animated = !$item.transaction.disablesAnimations
        source.onChange(of: Intent(id: item.map(identify), controller: target.map(ObjectIdentifier.init), origin: target?.parent(origin)), initial: true) { _, next in
            switch (item, target) {
            case (let shown?, let target?): bound.present(overlay, in: target, from: origin, animated: animated, clear: { item = item.map(identify) == next.id ? nil : item }) { content(shown) }
            case (nil, _), (_, nil): bound.withdraw(animated: animated)
            }
        }.onChange(of: EveryPass()) { item.map { shown in bound.update { content(shown) } } }.onDisappear { bound.withdraw(animated: false) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func overlay<Card: View>(_ overlay: Overlay, isPresented: Binding<Bool>, in controller: OverlayController? = nil, @ContentBuilder content: @escaping @MainActor () -> Card) -> some View {
        let shown = Binding<Bool?>(get: { isPresented.wrappedValue ? true : nil }, set: { isPresented.wrappedValue = $0 ?? false }).transaction(isPresented.transaction)
        return modifier(OverlayBinding(overlay: overlay, controller: controller, item: shown, identify: { $0 }) { _ in content() })
    }

    public func overlay<Item: Identifiable & Sendable, Card: View>(
        _ overlay: Overlay, item: Binding<Item?>, in controller: OverlayController? = nil, @ContentBuilder content: @escaping @MainActor (Item) -> Card
    ) -> some View { modifier(OverlayBinding(overlay: overlay, controller: controller, item: item, identify: \.id, content: content)) }

    public func overlay<Enum: CasePathable & Sendable, Case: Identifiable & Sendable, Card: View>(
        _ overlay: Overlay, item: Binding<Enum?>, case path: CaseKeyPath<Enum, Case>, in controller: OverlayController? = nil, @ContentBuilder content: @escaping @MainActor (Case) -> Card
    ) -> some View {
        let shown = Binding<Case?>(
            get: { item.wrappedValue?[case: path] }, set: { next in item.wrappedValue = next.map { path($0) } ?? (item.wrappedValue?[case: path] == nil ? item.wrappedValue : nil) }
        ).transaction(item.transaction)
        return self.overlay(overlay, item: shown, in: controller, content: content)
    }
}
