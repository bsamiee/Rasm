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
        @ObservationIgnored private(set) var confirmation: Task<Void, Never>?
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

        public func update<Content: View>(@ContentBuilder _ content: @escaping @MainActor () -> Content) {
            switch phase {
            case .finished: break
            default: self.content.update(content)
            }
        }

        public func dismiss(_ reason: DismissReason = .programmatic, animated: Bool = true) { controller?.dismiss(id, reason: reason, animated: animated) }

        public func dismissUnlessReplaced() { controller?.dismissUnlessReplaced(id) }

        public func holdReading(_ isHeld: Bool) { controller?.holdReading(isHeld, of: id) }

        public func renew() { controller?.renew(id) }

        func withdraw(animated: Bool) { controller?.withdraw(id, animated: animated) }

        func confirmClose(_ reason: DismissReason, resolve: @escaping @MainActor (Bool) -> Void) {
            switch (phase, overlay.shouldClose) {
            case (.confirmingClose(reason), let shouldClose?):
                confirmation = Task {
                    do {
                        try Task.checkCancellation()
                        let closes = await shouldClose(reason)
                        try Task.checkCancellation()
                        resolve(closes)
                    } catch { return }
                }
            default: break
            }
        }

        func enter(_ next: Phase) {
            switch phase {
            case .confirmingClose where next.confirmingClose == nil:
                confirmation.take()?.cancel()
                answer = next.endReason == nil ? nil : answer
            default: break
            }
            phase = next
            switch next {
            case .presented: shown.resolve(true)
            case .dismissing(let reason): onEnd.take()?(reason)
            case .finished(let reason):
                content.update { EmptyView() }
                shown.resolve(false)
                end.resolve(reason)
                onEnd.take()?(reason)
            case .queued, .presenting, .confirmingClose: break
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
            defer { presentation.answer = nil }
            switch await presentation.ended() {
            case .dismissed: return presentation.answer as? Output
            case nil:
                presentation.withdraw(animated: false)
                return nil
            case .replaced, .replacementUnavailable, .placementUnavailable, .timedOut, .overflowed, .ownerReleased, .invalidated: return nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var overlayPresentation: Overlay.Presentation? }
