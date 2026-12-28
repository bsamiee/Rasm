internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Keyboard
internal import OrderedCollections
internal import Privacy
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    final class InputEnvironment<Timing: Clock<Duration>>: Sendable {
        let policy: ActionPolicy
        let clock: Timing
        let held = Mutex<OrderedDictionary<InputContact, HeldContact>>([:])

        init(policy: ActionPolicy, clock: Timing) {
            self.policy = policy
            self.clock = clock
        }

        func timeline(for inputs: [Input<Sample>], clickState: Int64, using held: CGEventSourceStateID?) async throws(AutomationError) -> sending InputTimeline {
            try await LoginSession.require()
            switch CGPreflightPostEventAccess() {
            case false: throw .privacy(Permission.postEvent.missing ?? .denied(.postEvent, to: nil))
            case true: break
            }
            let timing = policy.inputTiming
            let source: CGEventSource =
                switch CGEventSource(stateID: held ?? .privateState) {
                case let source?: source
                case nil: throw .refused
                }
            let keyboardType = source.keyboardType
            let translated = inputs.filter { $0.contact.key?.followsLayout == true }
            let layout: KeyboardLayout.Source? = translated.isEmpty ? nil : translated.contains { !$0.modifiers.isDisjoint(with: [.command, .control]) } ? .selectedOrASCII : .selected
            let points = inputs.contains { input in !input.path.isEmpty || input.contact.wheel != nil }
            let host = await MainActor.run {
                (
                    displays: points ? Display.screens() : [], doubleClick: Duration.seconds(NSEvent.doubleClickInterval), delay: Duration.seconds(NSEvent.keyRepeatDelay),
                    interval: Duration.seconds(NSEvent.keyRepeatInterval), keyboard: layout.map { KeyboardLayout.candidates(from: $0, keyboardType: keyboardType) }
                )
            }
            let keyRepeat = host.delay > .zero && host.interval > .zero ? (host.delay, host.interval) : nil
            var generator = SystemRandomNumberGenerator()
            let chunks = try inputs.map { input throws(AutomationError) in
                let events = try input.timeline(
                    doubleClick: host.doubleClick, keyRepeat: keyRepeat, frame: { at throws(AutomationError) in try frame(at: at, among: host.displays) },
                    layout: { character, modifiers in
                        switch modifiers.isDisjoint(with: [.command, .control]) {
                        case true: host.keyboard?.primary?.strokes(typing: character, holding: modifiers)
                        case false: host.keyboard?.layouts.firstNonNil { $0.stroke(forShortcut: character, holding: modifiers) }.map { [$0] }
                        }
                    }, clickState: clickState, using: &generator, source: source, timing: timing)
                let dwell = input.isStationaryHover && (input.modifiers.isEmpty || input.pacing.edge == .down) ? input.pacing.hold : .zero
                let held = input.pacing.edge == .down ? input.contact : nil
                return events.last.map { last in (held: held, events: events, dwell: dwell, end: last.offset + dwell) }
            }.compactMap(\.self)
            let shifts = chunks.dropLast().reductions(Duration.zero) { shift, chunk in shift + chunk.end + timing.textStrokeSpacing }
            let dwell: Duration =
                switch chunks.last {
                case nil: throw .refused
                case let last? where (shifts.last ?? .zero) + last.end > timing.replyLimit: throw .pastReplyDeadline(timing.replyLimit)
                case let last?: last.dwell
                }
            let partials = chunks.compactMap { chunk in
                chunk.held.map { contact in
                    let lastClick = chunk.events.last { sample in
                        switch sample.transition {
                        case .press(.button), .release(.button), .update(.button): true
                        default: false
                        }
                    }
                    return (contact: contact, clickState: lastClick?.event.getIntegerValueField(.mouseEventClickState) ?? clickState)
                }
            }
            let events = zip(chunks, shifts).flatMap { chunk, shift in
                chunk.events.map { sample in InputTimeline.TimedEvent(offset: shift + sample.offset, event: sample.event, transition: sample.transition) }
            }
            return InputTimeline(source: source, events: events, partials: partials, dwellAfterLastEvent: dwell)
        }

        private func frame(at: SIMD2<Double>, among displays: [Display]) throws(AutomationError) -> Duration {
            let shown = displays.filter { display in display.bounds.contains(CGPoint(x: at.x, y: at.y)) }
            return switch (shown.isEmpty, shown.compactMap(\.refreshInterval).max()) {
            case (true, _): throw .outsideDisplays
            case (false, let refresh?): refresh
            case (false, nil): throw .absent
            }
        }
    }
}
