internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Errors
internal import Foundation
internal import KeyLayout
internal import Synchronization
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    final class InputEnvironment<Timing: Clock<Duration>>: Sendable {
        let policy: ActionPolicy
        let clock: Timing
        let held = Mutex<[Input.Contact: HeldContact]>([:])
        private let keyboard: KeyboardLayout?
        private let frames: [CGDirectDisplayID: Duration]
        private let cursor: CursorController
        private let doubleClick: Duration
        private let keyRepeat: (delay: Duration, interval: Duration)?

        init(for steps: [ActionStep], connection: ServerConnection, policy: ActionPolicy, clock: Timing) async throws(DomainError<AutomationReason>) {
            let typed = steps.first { step in
                switch step.action {
                case .set, .input(.key, _, _, _, _, _, _, _): true
                case .arrange, .press, .select, .replace, .input: false
                }
            }
            let host = try await DomainError<AutomationReason>.catching {
                try await MainActor.run {
                    (
                        frames: Display.refreshIntervals(), doubleClick: Duration.seconds(NSEvent.doubleClickInterval), delay: Duration.seconds(NSEvent.keyRepeatDelay),
                        interval: Duration.seconds(NSEvent.keyRepeatInterval),
                        keyboard: try typed.map { (_: ActionStep) throws -> KeyboardLayout in
                            switch CGEventSource(stateID: .privateState) {
                            case let source?: try KeyboardLayout.current(keyboardType: source.keyboardType)
                            case nil: throw DomainError<AutomationReason>(subject: "private event source", reason: .refused)
                            }
                        }
                    )
                }
            }
            self.policy = policy
            self.clock = clock
            keyboard = host.keyboard
            frames = host.frames
            cursor = CursorController(connection: connection)
            doubleClick = host.doubleClick
            keyRepeat = host.delay > .zero && host.interval > .zero ? (host.delay, host.interval) : nil
        }

        func timeline(
            for inputs: [Input], clickState: Int64, using generator: inout some RandomNumberGenerator
        ) throws(DomainError<AutomationReason>) -> (events: [(offset: Duration, event: CGEvent)], partials: [(input: Input, edge: Input.Edge, clickState: Int64)]) {
            let chunks = try inputs.map { input throws(DomainError<AutomationReason>) in
                (
                    input: input,
                    events: try input.timeline(
                        doubleClick: doubleClick, keyRepeat: keyRepeat, frame: frame(at:), layout: { character, modifiers in keyboard?.strokes(typing: character, holding: modifiers) },
                        clickState: clickState, using: &generator)
                )
            }
            let shifts = chunks.reductions(Duration.zero) { shift, chunk in shift + (chunk.events.last?.offset ?? .zero) }
            let partials: [(input: Input, edge: Input.Edge, clickState: Int64)] = chunks.compactMap { input, events in
                (input.edges.count == 1 ? input.edges.first : nil).flatMap { edge in events.last.map { last in (input, edge, last.event.getIntegerValueField(.mouseEventClickState)) } }
            }
            return (zip(chunks, shifts).flatMap { chunk, shift in chunk.events.map { offset, event in (offset: shift + offset, event: event) } }, partials)
        }

        private func frame(at sample: SIMD2<Double>?) throws(DomainError<AutomationReason>) -> Duration {
            let at =
                switch sample ?? cursor.cursorLocation().map({ point in SIMD2<Double>(point.x, point.y) }) {
                case let at?: at
                case nil: throw .init(subject: "pointer location", reason: .absent)
                }
            let subject = "input at \(at.coordinates)"
            let displays = try DomainError<AutomationReason>.catching(
                subject: subject,
                as: { (failure: DomainError<DesktopReason>) in
                    switch failure.reason {
                    case .graphics(let status): .windowServer(status)
                    case .size: .foundation(failure as NSError)
                    }
                }
            ) { () throws(DomainError<DesktopReason>) in try Display.ids(.at(CGPoint(x: at.x, y: at.y))) }
            return switch (displays.first, displays.compactMap { id in frames[id] }.max()) {
            case (nil, _): throw .init(subject: subject, reason: .outsideDisplays)
            case (_?, let refresh?): refresh
            case (_?, nil): throw .init(subject: "frame interval of \(subject)", reason: .absent)
            }
        }
    }
}
