internal import AppKit
internal import CoreGraphics
internal import Desktop
internal import Errors
internal import Foundation
internal import KeyLayout
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep.InputEnvironment {
    struct Timeline {
        let events: [(offset: Duration, event: CGEvent)]
        let partials: [(input: Input, edge: Input.Edge, indices: Range<Int>)]
    }

    init(
        for steps: [ActionStep],
        keyboardType: CGEventSourceKeyboardType,
        connection: ServerConnection,
        policy: ActionPolicy,
    ) async throws(DomainError<AutomationReason>) {
        let typing = steps.contains { step in
            switch step.action {
                case .set, .input(.key, _, _, _, _, _, _, _): true
                case .arrange, .press, .select, .replace, .input: false
            }
        }
        let (frames, doubleClick, delay, interval, resolved):
            (
                [CGDirectDisplayID: Duration], Duration, Duration, Duration, Result<KeyboardLayout?, DomainError<KeyLayoutReason>>
            ) = await MainActor.run {
                (
                    Display.refreshIntervals(),
                    .seconds(NSEvent.doubleClickInterval),
                    .seconds(NSEvent.keyRepeatDelay),
                    .seconds(NSEvent.keyRepeatInterval),
                    Result { () throws(DomainError<KeyLayoutReason>) in try typing ? KeyboardLayout.current(keyboardType: keyboardType) : nil },
                )
            }
        let keyboard: KeyboardLayout? =
            switch resolved {
                case .success(let layout): layout
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        self.policy = policy
        layout = { character, modifiers in keyboard?.strokes(typing: character, holding: modifiers) }
        frame = { (at: SIMD2<Double>?) throws(DomainError<AutomationReason>) in
            guard let point = at.map({ point in CGPoint(x: point.x, y: point.y) }) ?? CursorController(connection: connection).cursorLocation() else {
                throw DomainError<AutomationReason>(subject: "pointer location", reason: .absent)
            }
            let subject = "input at \(SIMD2<Double>(point.x, point.y).coordinates)"
            let displays: [Display] =
                switch Result(catching: { () throws(DomainError<DesktopReason>) in try Display.displays(at: point) }) {
                    case .success(let displays): displays
                    case .failure(let error):
                        throw switch error.reason {
                            case .graphics(let status): DomainError<AutomationReason>(subject: subject, reason: .windowServer(status))
                            case .size: DomainError<AutomationReason>(subject: subject, reason: .foundation(error as NSError))
                        }
                }
            let refresh = displays.compactMap { display in frames[display.id] }.max()
            return switch (displays.isEmpty, refresh) {
                case (true, _): throw DomainError<AutomationReason>(subject: subject, reason: .outsideDisplays)
                case (false, .some(let refresh)): refresh
                case (false, .none): throw DomainError<AutomationReason>(subject: "frame interval of \(subject)", reason: .absent)
            }
        }
        self.doubleClick = doubleClick
        keyRepeat = delay > .zero && interval > .zero ? (delay, interval) : nil
    }

    func timeline(for inputs: [Input], clickState: Int64, using generator: inout some RandomNumberGenerator) throws(DomainError<AutomationReason>) -> Timeline {
        let chunks = try inputs.map { input throws(DomainError<AutomationReason>) in
            (
                input: input,
                events: try input.timeline(
                    doubleClick: doubleClick,
                    keyRepeat: keyRepeat,
                    frame: frame,
                    layout: layout,
                    clickState: clickState,
                    using: &generator,
                ),
            )
        }
        let combined: (events: [(offset: Duration, event: CGEvent)], partials: [(input: Input, edge: Input.Edge, indices: Range<Int>)]) = chunks.reduce(into: ([], [])) { acc, chunk in
            let shift = acc.events.last?.offset ?? .zero
            let start = acc.events.count
            acc.events.append(contentsOf: chunk.events.map { offset, event in (shift + offset, event) })
            if chunk.input.edges.count == 1, let edge = chunk.input.edges.first, start < acc.events.count {
                acc.partials.append((chunk.input, edge, start..<acc.events.count))
            }
        }
        return Timeline(events: combined.events, partials: combined.partials)
    }
}
