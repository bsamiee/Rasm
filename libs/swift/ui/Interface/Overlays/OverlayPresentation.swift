internal import CasePathsCore
internal import Concurrency
public import Foundation
internal import Observation
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    @MainActor @Observable public final class Presentation: Identifiable {
        public nonisolated let id: Tagged<Presentation, UUID> = Tagged()
        public let overlay: Overlay
        public private(set) var phase = Phase.queued
        public internal(set) var depth = 0
        public internal(set) var isEscapeArmed = false
        var exposure = OverlaySchedule.Exposure.hidden
        public var backdropOpacity = 1.0

        let content = OverlayContent()
        let origin: CGPoint?

        @ObservationIgnored private(set) weak var controller: OverlayController?
        @ObservationIgnored private(set) var confirmation: Task<Void, any Error>?
        @ObservationIgnored fileprivate(set) var answer: (any Sendable)?
        @ObservationIgnored private var onEnd: (@MainActor (EndReason) -> Void)?
        @ObservationIgnored private var wording: (@Sendable (Locale) -> AttributedString)?
        @ObservationIgnored private var isHeldByCaller = false
        @ObservationIgnored private var readers: Set<UUID> = []
        @ObservationIgnored private var banner: UUID?
        @ObservationIgnored let shown = Deferred<Bool, Never>()
        @ObservationIgnored private let end = Deferred<EndReason, Never>()

        init(_ overlay: Overlay, controller: OverlayController, announcing wording: (@Sendable (Locale) -> AttributedString)? = nil, onEnd: (@MainActor (EndReason) -> Void)? = nil) {
            (self.overlay, self.controller, self.wording, self.onEnd, origin) = (overlay, controller, wording, onEnd, controller.pressOrigin)
        }

        var announces: Bool { overlay.announcement != nil || wording != nil }

        // --- [WAITING]

        public func isPresented() async -> Bool { await shown.outcome()?.get() ?? false }
        public func ended() async -> EndReason? { await end.outcome()?.get() }

        // --- [CONTROL]

        public func update<Content: View>(@ContentBuilder _ content: @escaping @MainActor () -> Content) {
            switch phase {
            case .finished: ()
            case .queued, .presenting, .presented, .confirmingClose, .dismissing:
                self.content.update(content)
                banner = nil
                controller?.send(.automaticTimeoutHeld(id, nil))
            }
        }

        public func dismiss(_ reason: DismissReason = .programmatic, animated: Bool = true) { controller?.send(.dismiss(id, reason, animated: animated)) }
        public func dismissUnlessReplaced() { controller?.send(.dismissUnlessReplaced(id)) }
        public func holdReading(_ isHeld: Bool) { hold(byCaller: isHeld, readers: readers) }
        public func renew() { controller?.send(.renewed(id)) }

        func holdReading(_ isHeld: Bool, by source: UUID) { hold(byCaller: isHeldByCaller, readers: isHeld ? readers.union([source]) : readers.subtracting([source])) }
        func holdAutomaticTimeout(_ isHeld: Bool?, by source: UUID) {
            switch isHeld {
            case let held?:
                banner = source
                controller?.send(.automaticTimeoutHeld(id, held))
            case nil where banner == source:
                banner = nil
                controller?.send(.automaticTimeoutHeld(id, true))
            case nil: ()
            }
        }

        func takeAnnouncement(in locale: Locale) -> AttributedString? {
            let wording = wording.take()
            return overlay.announcement ?? wording?(locale)
        }

        func withdraw(animated: Bool) { controller?.send(.withdraw(id, animated: animated)) }

        func confirmClose(_ reason: DismissReason, resolve: @escaping @MainActor (Bool) -> Void) {
            confirmation = overlay.shouldClose.map { shouldClose in
                Task {
                    try Task.checkCancellation()
                    let closes = await shouldClose(reason)
                    try Task.checkCancellation()
                    resolve(closes)
                }
            }
        }

        func enter(_ next: Phase, replying: Bool = false) {
            switch next {
            case phase: return
            default: break
            }
            let isConfirming = next.confirmingClose != nil
            let superseded = phase.confirmingClose != nil || isConfirming || phase.isLive && next == .queued || phase.endReason == nil && next.endReason != nil
            answer = !replying && superseded ? nil : answer
            let settled = isConfirming ? nil : confirmation.take()
            settled?.cancel()
            phase = next
            switch next {
            case .dismissing(let reason): onEnd.take()?(reason)
            case .finished(let reason):
                content.update { EmptyView() }
                wording = nil
                shown.resolve(false)
                end.resolve(reason)
                onEnd.take()?(reason)
            case .queued, .presenting, .presented, .confirmingClose: ()
            }
        }

        private func hold(byCaller isHeld: Bool, readers next: Set<UUID>) {
            let previous = isHeldByCaller || !readers.isEmpty
            let held = isHeld || !next.isEmpty
            (isHeldByCaller, readers) = (isHeld, next)
            (previous == held ? nil : controller)?.send(.readingHeld(id, held))
        }
    }

    @MainActor public struct Reply<Output: Sendable> {
        public let presentation: Presentation

        public func callAsFunction(_ output: Output) {
            switch (presentation.phase, presentation.answer) {
            case (.queued, nil), (.presenting, nil), (.presented, nil):
                presentation.answer = output
                presentation.controller?.send(.reply(presentation.id))
            case (_, _): ()
            }
        }

        func value() async -> Output? {
            defer { presentation.answer = nil }
            switch await presentation.ended() {
            case .dismissed(.programmatic): return presentation.answer as? Output
            case nil:
                presentation.withdraw(animated: false)
                return nil
            case .dismissed, .replaced, .replacementUnavailable, .placementUnavailable, .timedOut, .overflowed, .ownerReleased, .invalidated: return nil
            }
        }
    }
}

@MainActor @Observable final class OverlayContent {
    private(set) var view: @MainActor () -> AnyView = { AnyView(EmptyView()) }

    func update<Content: View>(_ content: @escaping @MainActor () -> Content) { view = { AnyView(content()) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var overlayPresentation: Overlay.Presentation? }
