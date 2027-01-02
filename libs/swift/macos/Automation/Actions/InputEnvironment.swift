internal import Algorithms
internal import AppKit
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Keyboard
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Synchronization
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    final class InputEnvironment<Timing: Clock<Duration>>: Sendable {
        struct Host: Sendable {
            let displays: [Display]
            let doubleClick: Duration
            let keyRepeat: (delay: Duration, interval: Duration)?
            let keyboard: (primary: KeyboardLayout?, layouts: [KeyboardLayout])?
        }

        let policy: ActionPolicy
        let clock: Timing
        let held = Mutex<OrderedDictionary<InputContact, HeldContact>>([:])

        init(policy: ActionPolicy, clock: Timing) {
            self.policy = policy
            self.clock = clock
        }

        // --- [HELD_CONTACTS]

        func contact(endedBy input: Input<PointerTarget>, on target: ElementReference?, in windows: [CGWindowID], through allowed: ArraySlice<InputRoute.Kind>) throws(AutomationError) -> HeldContact?
        {
            try held.withLock { contacts throws(AutomationError) in
                switch (contacts[input.contact], input.timing.edge) {
                case (let exact?, .up?): return try exact.lifted(by: input, on: target, in: windows, through: allowed)
                case (.some, .down?), (.some, nil): throw .refused
                case (nil, .up?) where input.contact.wheel?.unit == .pixel:
                    let matches = contacts.values.lazy.filter { $0.contact.wheel?.unit == .pixel && $0.matches(windows) && allowed.contains($0.route.destination.kind) }
                    try AutomationError.require(matches.dropFirst().isEmpty, .refused)
                    return matches.first
                case (nil, _): return nil
                }
            }
        }

        func requireFree(_ inputs: [Input<Sample>]) throws(AutomationError) {
            try held.withLock { contacts throws(AutomationError) in try AutomationError.require(!inputs.contains { $0.timing.edge != .up && contacts[$0.contact] != nil }, .refused) }
        }

        func heldKeys(besides lifted: HeldContact?) -> [(code: CGKeyCode, window: CGWindowID, receiver: ProcessInstance)] {
            held.withLock { contacts in
                contacts.values.lazy.filter { $0.contact != lifted?.contact }.compactMap { contact in
                    contact.stroke.flatMap { stroke in stroke.code == Key.unmappedCode ? nil : (stroke.code, contact.window.id, contact.receiver) }
                }
            }
        }

        func drain() -> [AutomationError] {
            let contacts = held.withLock { contacts in exchange(&contacts, with: [:]) }
            return contacts.values.reversed().flatMap { contact in contact.release.post() }
        }

        // --- [PLANNING]

        func timeline(for inputs: [Input<Sample>], releasing held: HeldContact?) async throws(AutomationError) -> sending InputTimeline {
            _ = try await AutomationError.catching { try await LoginSession.require(clock: clock) }
            try AutomationError.require(CGPreflightPostEventAccess(), Permission.postEvent.missing.map(AutomationError.privacy) ?? .refused)
            let translated = inputs.lazy.filter { input in held?.stroke == nil && input.contact.key?.followsLayout == true }
            let isShortcut = translated.contains { input in !input.modifiers.isDisjoint(with: [.command, .control]) }
            let layout: KeyboardLayout.Source? = isShortcut ? .selectedOrASCII : translated.isEmpty ? nil : .selected
            let needsRefresh = inputs.contains { !$0.framed.isEmpty }
            let host = await Host(reading: layout, displays: needsRefresh)
            var generator = SystemRandomNumberGenerator()
            return try assemble(inputs, clickState: held?.clickState ?? 1, releasing: held, on: host, using: &generator) { () throws(AutomationError) in
                try AutomationError.require(CGEventSource(stateID: .privateState), or: .refused)
            }
        }

        func assemble(
            _ inputs: [Input<Sample>], clickState: Int64, releasing held: HeldContact?, on host: Host, using generator: inout some RandomNumberGenerator & Sendable,
            creating create: () throws(AutomationError) -> sending CGEventSource
        ) throws(AutomationError) -> sending InputTimeline {
            let owed: PendingReleases
            switch (held, host.keyboard?.primary ?? host.keyboard?.layouts.first) {
            case (let held?, _): owed = try AutomationError.require(held.release.take(), or: .refused)
            case (nil, let layout?):
                let source = try create()
                source.keyboardType = layout.keyboardType
                owed = PendingReleases(source: source)
            case (nil, nil): owed = try PendingReleases(source: create())
            }
            do throws(AutomationError) {
                let plan = try schedule(inputs, clickState: clickState, releasing: held, holdingPen: held == nil ? nil : owed.holdsPen, on: host, from: owed.source, using: &generator)
                return InputTimeline(owed: owed, events: plan.events, partials: plan.partials, dwellAfterLastEvent: plan.dwell)
            } catch {
                held?.release.restore(owed)
                throw error
            }
        }

        private func schedule(
            _ inputs: [Input<Sample>], clickState: Int64, releasing held: HeldContact?, holdingPen: Bool?, on host: Host, from source: CGEventSource, using generator: inout some RandomNumberGenerator
        ) throws(AutomationError) -> (events: [InputTimeline.TimedEvent], partials: [InputTimeline.Partial], dwell: Duration) {
            let timing = policy.inputTiming
            let chunks = try inputs.map { input throws(AutomationError) in
                let (events, partial) = try input.timeline(
                    doubleClick: host.doubleClick, keyRepeat: host.keyRepeat, frame: host.frame(at:),
                    layout: { character, modifiers in host.keyboard.flatMap { maps in KeyboardLayout.strokes(for: character, holding: modifiers, on: maps) } }, clickState: clickState,
                    using: &generator, source: source, policy: timing, releasing: held?.stroke, holdingPen: input.contact.button == nil ? nil : holdingPen)
                let dwell = input.isStationaryHover && (input.modifiers.isEmpty || input.timing.edge == .down) ? input.timing.hold : .zero
                return events.last.map { last in (partial: partial, events: events, dwell: dwell, end: last.offset + dwell) }
            }.compactMap(\.self)
            let last = try AutomationError.require(chunks.last, or: .refused)
            let shifts = chunks.dropLast().reductions(Duration.zero) { shift, chunk in shift + chunk.end + timing.textStrokeSpacing }
            try AutomationError.require((shifts.last ?? .zero) + last.end <= timing.replyLimit, .pastReplyDeadline(timing.replyLimit))
            let events =
                chunks.count == 1
                ? last.events
                : zip(chunks, shifts).flatMap { chunk, shift in
                    chunk.events.map { sample in InputTimeline.TimedEvent(offset: shift + sample.offset, event: sample.event, transition: sample.transition) }
                }
            return (events, chunks.compactMap(\.partial), last.dwell)
        }
    }
}

extension ActionStep.InputEnvironment.Host {
    @MainActor init(reading layout: KeyboardLayout.Source?, displays: Bool) {
        let (delay, interval) = (Duration.seconds(NSEvent.keyRepeatDelay), Duration.seconds(NSEvent.keyRepeatInterval))
        self.displays = displays ? Display.screens() : []
        doubleClick = .seconds(NSEvent.doubleClickInterval)
        keyRepeat = delay > .zero && interval > .zero ? (delay, interval) : nil
        keyboard = layout.map { layout in KeyboardLayout.candidates(from: layout) }
    }

    fileprivate func frame(at point: SIMD2<Double>) throws(AutomationError) -> Duration {
        let location = CGPoint(x: point.x, y: point.y)
        let shown = displays.lazy.filter { $0.bounds.contains(location) }
        return try AutomationError.require(shown.compactMap(\.refreshInterval).max(), or: shown.isEmpty ? .outsideDisplays : .absent)
    }
}

extension ActionStep {
    struct HeldContact: Sendable {
        let contact: InputContact
        let stroke: Stroke?
        let modifiers: Set<Modifier>
        let target: ElementReference?
        let host: CGWindowID
        let clickState: Int64
        let route: InputRoute
        let window: WindowRecord
        let receiver: ProcessInstance
        let release: InputRoute.Release

        func matches(_ windows: [CGWindowID]) -> Bool { windows.isEmpty || windows.contains(host) || windows.contains(window.id) }

        func lifted(by input: Input<PointerTarget>, on target: ElementReference?, in windows: [CGWindowID], through allowed: ArraySlice<InputRoute.Kind>) throws(AutomationError) -> Self {
            try AutomationError.require(allowed.contains(route.destination.kind), .undelivered(routes: []))
            try AutomationError.require(matches(windows) && (!input.contact.isKeyboard || target == nil || target == self.target), .refused)
            return self
        }

        func settle<Timing: Clock<Duration>>(in environment: InputEnvironment<Timing>, posted: Int) {
            environment.held.withLock { contacts in
                let current = contacts[contact]
                contacts[contact] = posted > 0 && current?.release === release ? nil : current
            }
        }
    }
}
