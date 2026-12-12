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
    final class InputEnvironment: Sendable {
        let policy: ActionPolicy
        let keyboard: KeyboardLayout?
        let frames: [CGDirectDisplayID: Duration]
        let cursor: CursorController
        let doubleClick: Duration
        let keyRepeat: (delay: Duration, interval: Duration)?
        let held = Mutex<[Input.Contact: HeldContact]>([:])
        let clock = ContinuousClock()

        init(for steps: [ActionStep], connection: ServerConnection, policy: ActionPolicy) async throws(DomainError<AutomationReason>) {
            let typing = steps.contains { step in
                switch step.action {
                case .set, .input(.key, _, _, _, _, _, _, _): true
                case .arrange, .press, .select, .replace, .input: false
                }
            }
            let host = try await DomainError<AutomationReason>.catching {
                try await MainActor.run {
                    let keyboard: KeyboardLayout? =
                        switch (typing, typing ? CGEventSource(stateID: .privateState) : nil) {
                        case (false, _): nil
                        case (true, let source?): try KeyboardLayout.current(keyboardType: source.keyboardType)
                        case (true, nil): throw DomainError<AutomationReason>(subject: "private event source", reason: .refused)
                        }
                    return (
                        frames: Display.refreshIntervals(), doubleClick: Duration.seconds(NSEvent.doubleClickInterval), delay: Duration.seconds(NSEvent.keyRepeatDelay),
                        interval: Duration.seconds(NSEvent.keyRepeatInterval), keyboard: keyboard
                    )
                }
            }
            self.policy = policy
            keyboard = host.keyboard
            frames = host.frames
            cursor = CursorController(connection: connection)
            doubleClick = host.doubleClick
            keyRepeat = host.delay > .zero && host.interval > .zero ? (host.delay, host.interval) : nil
        }

        func frame(at sample: SIMD2<Double>?) throws(DomainError<AutomationReason>) -> Duration {
            let point =
                switch sample.map({ sample in CGPoint(x: sample.x, y: sample.y) }) ?? cursor.cursorLocation() {
                case let point?: point
                case nil: throw .init(subject: "pointer location", reason: .absent)
                }
            let subject = "input at \(SIMD2<Double>(point.x, point.y).coordinates)"
            let displays = try DomainError<AutomationReason>.catching(
                subject: subject,
                as: { (failure: DomainError<DesktopReason>) in
                    switch failure.reason {
                    case .graphics(let status): .windowServer(status)
                    case .size: .foundation(failure as NSError)
                    }
                }
            ) { () throws(DomainError<DesktopReason>) in try Display.ids(at: point) }
            return switch (displays.isEmpty, displays.compactMap { id in frames[id] }.max()) {
            case (true, _): throw .init(subject: subject, reason: .outsideDisplays)
            case (false, let refresh?): refresh
            case (false, nil): throw .init(subject: "frame interval of \(subject)", reason: .absent)
            }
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
                switch (input.edges.count, input.edges.first, events.last) {
                case (1, let edge?, let last?): (input, edge, last.event.getIntegerValueField(.mouseEventClickState))
                case (_, _, _): nil
                }
            }
            return (zip(chunks, shifts).flatMap { chunk, shift in chunk.events.map { offset, event in (offset: shift + offset, event: event) } }, partials)
        }
    }
}
