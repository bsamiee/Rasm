internal import CasePathsCore
internal import Concurrency
public import Foundation
internal import Observation
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class OverlayContent {
    private(set) var view: @MainActor () -> AnyView = { AnyView(EmptyView()) }

    func update<Content: View>(_ content: @escaping @MainActor () -> Content) { view = { AnyView(content()) } }
}

extension Overlay {
    @MainActor @Observable public final class Presentation: Identifiable {
        public nonisolated let id: Tagged<Presentation, UUID> = Tagged()
        public let overlay: Overlay
        public private(set) var phase = Phase.queued
        public internal(set) var depth = 0
        public internal(set) var isEscapeArmed = false
        public var backdropOpacity = 1.0

        let content = OverlayContent()
        let origin: CGPoint?
        @ObservationIgnored private(set) weak var controller: OverlayController?
        @ObservationIgnored fileprivate var answer: (any Sendable)?
        @ObservationIgnored private var onEnd: (@MainActor (EndReason) -> Void)?
        @ObservationIgnored private let shown = Deferred<Bool, Never>()
        @ObservationIgnored private let end = Deferred<EndReason, Never>()

        init(_ overlay: Overlay, controller: OverlayController, onEnd: (@MainActor (EndReason) -> Void)? = nil) {
            (self.overlay, self.controller, self.onEnd, origin) = (overlay, controller, onEnd, controller.pressOrigin)
        }

        // --- [WAITING]

        public func isPresented() async -> Bool { await shown.outcome()?.get() ?? false }

        public func ended() async -> EndReason? { await end.outcome()?.get() }

        // --- [CONTROL]

        public func update<Content: View>(@ContentBuilder _ content: @escaping @MainActor () -> Content) { self.content.update(content) }

        public func dismiss(_ reason: DismissReason = .programmatic, animated: Bool = true) { controller?.dismiss(id, reason: reason, animated: animated) }

        public func dismissUnlessReplaced() { controller?.dismissUnlessReplaced(id) }

        public func holdReading(_ isHeld: Bool) { controller?.holdReading(isHeld, of: id) }

        public func renew() { controller?.renew(id) }

        func withdraw(animated: Bool) { controller?.withdraw(id, animated: animated) }

        func enter(_ next: Phase) {
            answer = phase.confirmingClose != nil && next.isLive && next.confirmingClose == nil ? nil : answer
            phase = next
            next.endReason.map { onEnd.take()?($0) }
            switch next {
            case .presented: shown.resolve(true)
            case .finished(let reason):
                shown.resolve(false)
                end.resolve(reason)
            case .queued, .presenting, .confirmingClose, .dismissing: break
            }
        }
    }

    @MainActor public struct Reply<Output: Sendable> {
        public let presentation: Presentation

        public func callAsFunction(_ output: Output) {
            switch presentation.phase {
            case .queued, .presenting, .presented:
                presentation.answer = output
                presentation.dismiss()
            case .confirmingClose, .dismissing, .finished: break
            }
        }

        func value() async -> Output? {
            switch await presentation.ended() {
            case .dismissed: presentation.answer as? Output
            case .replaced, .replacementUnavailable, .timedOut, .overflowed, .ownerReleased, .invalidated, nil: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var overlayPresentation: Overlay.Presentation? }
