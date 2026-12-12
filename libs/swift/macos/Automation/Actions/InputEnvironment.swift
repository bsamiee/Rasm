internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Keyboard
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import Synchronization
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    final class InputEnvironment<Timing: Clock<Duration>>: Sendable {
        let policy: ActionPolicy
        let clock: Timing
        let held = Mutex<OrderedDictionary<Input.Contact, HeldContact>>([:])
        private let cursor: CursorController

        init(connection: ServerConnection, policy: ActionPolicy, clock: Timing) {
            self.policy = policy
            self.clock = clock
            cursor = CursorController(connection: connection)
        }

        func timeline(
            for inputs: [Input], clickState: Int64, using held: Input.Source?
        ) async throws(DomainError<AutomationReason>) -> (source: Input.Source, events: [Input.TimedEvent], partials: [(index: Int, edge: ActionStep.Edge, clickState: Int64)]) {
            try LoginSession.require("posting input")
            let source: Input.Source =
                switch held ?? Input.Source() {
                case let source?: source
                case nil: throw .init(subject: "private event source", reason: .refused)
                }
            let keyboardType = source.keyboardType
            let translates = inputs.contains { input in
                switch input.contact {
                case .key(.character): true
                case .button, .hover, .wheel, .key(.code), .key(.special), .text, .modifiers: false
                }
            }
            let points = inputs.contains { input in !input.path.isEmpty || input.contact.wheel != nil }
            let host = try await DomainError<AutomationReason>.catching {
                try await MainActor.run {
                    let keyboard: KeyboardLayout? =
                        switch translates {
                        case true:
                            switch Result(catching: { () throws(DomainError<KeyboardReason>) in try KeyboardLayout.current(keyboardType: keyboardType) }) {
                            case .success(let layout): layout
                            case .failure(let failure) where failure.reason == .absent: nil
                            case .failure(let failure): throw failure
                            }
                        case false: nil
                        }
                    return (
                        frames: points ? Display.refreshIntervals() : [:], doubleClick: Duration.seconds(NSEvent.doubleClickInterval), delay: Duration.seconds(NSEvent.keyRepeatDelay),
                        interval: Duration.seconds(NSEvent.keyRepeatInterval), keyboard: keyboard
                    )
                }
            }
            let keyRepeat = host.delay > .zero && host.interval > .zero ? (host.delay, host.interval) : nil
            var generator = SystemRandomNumberGenerator()
            let chunks = try inputs.map { input throws(DomainError<AutomationReason>) in
                (
                    input: input,
                    events: try source.withSource { native throws(DomainError<AutomationReason>) in
                        try input.timeline(
                            doubleClick: host.doubleClick, keyRepeat: keyRepeat, frame: { at throws(DomainError<AutomationReason>) in try frame(at: at, intervals: host.frames) },
                            layout: { character, modifiers in host.keyboard?.strokes(typing: character, holding: modifiers) }, clickState: clickState, source: native, using: &generator)
                    }
                )
            }
            let shifts = chunks.reductions(Duration.zero) { shift, chunk in shift + (chunk.events.last?.offset ?? .zero) }
            let partials = chunks.indexed().compactMap { index, chunk -> (index: Int, edge: ActionStep.Edge, clickState: Int64)? in
                let (input, events) = chunk
                let lastClick = events.last { sample in
                    switch sample.transition {
                    case .press(.button), .release(.button), .update(.button): true
                    default: false
                    }
                }
                return (input.edges.count == 1 && !events.isEmpty ? input.edges.first : nil).map { edge in (index, edge, lastClick?.event.getIntegerValueField(.mouseEventClickState) ?? clickState) }
            }
            return (
                source,
                zip(chunks, shifts).flatMap { chunk, shift in chunk.events.map { sample in Input.TimedEvent(offset: shift + sample.offset, event: sample.event, transition: sample.transition) } },
                partials
            )
        }

        private func frame(at sample: SIMD2<Double>?, intervals: [CGDirectDisplayID: Duration]) throws(DomainError<AutomationReason>) -> Duration {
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
            return switch (displays.first, displays.compactMap { id in intervals[id] }.max()) {
            case (nil, _): throw .init(subject: subject, reason: .outsideDisplays)
            case (_?, let refresh?): refresh
            case (_?, nil): throw .init(subject: "frame interval of \(subject)", reason: .absent)
            }
        }
    }
}
