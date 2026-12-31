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
            try AutomationError.require(allowed.contains(route.kind), .undelivered(routes: []))
            try AutomationError.require(matches(windows) && (!input.contact.isKeyboard || target == nil || target == self.target), .refused)
            return self
        }
    }
}

extension ActionStep {
    final class InputEnvironment<Timing: Clock<Duration>>: Sendable {
        let policy: ActionPolicy
        let clock: Timing
        let held = Mutex<OrderedDictionary<InputContact, HeldContact>>([:])

        init(policy: ActionPolicy, clock: Timing) {
            self.policy = policy
            self.clock = clock
        }

        // --- [HELD_CONTACTS]

        func contact(
            endedBy input: Input<PointerTarget>, on target: ElementReference?, in windows: [CGWindowID], through allowed: ArraySlice<InputRoute.Kind>
        ) throws(AutomationError) -> HeldContact? {
            try held.withLock { contacts throws(AutomationError) in
                let exact = contacts[input.contact]
                let scrolls = contacts.values.filter { contact in contact.contact.wheel?.unit == .pixel && contact.matches(windows) && allowed.contains(contact.route.kind) }
                let isLifting = input.pacing.edge == .up
                let isScrollLift = isLifting && exact == nil && input.contact.wheel?.unit == .pixel
                try AutomationError.require(isLifting ? !isScrollLift || scrolls.count <= 1 : exact == nil, .refused)
                return try (isScrollLift ? scrolls.first : isLifting ? exact : nil).map { contact throws(AutomationError) in try contact.lifted(by: input, on: target, in: windows, through: allowed) }
            }
        }

        func requireFree(_ inputs: [Input<Sample>]) throws(AutomationError) {
            try held.withLock { contacts throws(AutomationError) in try AutomationError.require(!inputs.contains { $0.pacing.edge != .up && contacts[$0.contact] != nil }, .refused) }
        }

        func heldKeys(besides lifted: HeldContact?) -> [(code: CGKeyCode, window: CGWindowID, receiver: ProcessInstance)] {
            held.withLock { contacts in
                contacts.values.filter { contact in contact.contact != lifted?.contact }.compactMap { contact in
                    contact.stroke.flatMap { stroke in stroke.code == Key.unmappedCode ? nil : (code: stroke.code, window: contact.window.id, receiver: contact.receiver) }
                }
            }
        }

        func settle(_ ended: HeldContact?) {
            held.withLock { contacts in contacts = contacts.filter { key, contact in key != ended?.contact || contact.release !== ended?.release } }
        }

        func drain() -> [AutomationError] {
            let contacts = held.withLock { contacts in exchange(&contacts, with: [:]) }
            return contacts.values.reversed().flatMap { contact in contact.release.post() }
        }

        // --- [TIMELINE]

        struct Host: Sendable {
            let displays: [Display]
            let doubleClick: Duration
            let keyRepeat: (delay: Duration, interval: Duration)?
            let keyboard: (primary: KeyboardLayout?, layouts: [KeyboardLayout])?

            @MainActor init(reading layout: KeyboardLayout.Source?, displays: Bool) {
                let (delay, interval) = (Duration.seconds(NSEvent.keyRepeatDelay), Duration.seconds(NSEvent.keyRepeatInterval))
                self.displays = displays ? Display.screens() : []
                doubleClick = .seconds(NSEvent.doubleClickInterval)
                keyRepeat = delay > .zero && interval > .zero ? (delay, interval) : nil
                keyboard = layout.map { layout in KeyboardLayout.candidates(from: layout) }
            }
        }

        func timeline(for inputs: [Input<Sample>], clickState: Int64, releasing held: HeldContact?) async throws(AutomationError) -> sending InputTimeline {
            _ = try await AutomationError.catching { try await LoginSession.require(clock: clock) }
            try AutomationError.require(CGPreflightPostEventAccess(), Permission.postEvent.missing.map(AutomationError.privacy) ?? .refused)
            let translated = inputs.filter { input in held?.stroke == nil && input.contact.key?.followsLayout == true }
            let isShortcut = translated.contains { input in !input.modifiers.isDisjoint(with: [.command, .control]) }
            let layout: KeyboardLayout.Source? = translated.isEmpty ? nil : isShortcut ? .selectedOrASCII : .selected
            let isPointing = inputs.contains { input in !input.isPixelLift && (!input.path.isEmpty || input.contact.wheel != nil) }
            let host = await MainActor.run { Host(reading: layout, displays: isPointing) }
            var generator = SystemRandomNumberGenerator()
            return try assemble(inputs, clickState: clickState, releasing: held, on: host, using: &generator) { () throws(AutomationError) in
                try AutomationError.require(CGEventSource(stateID: .privateState), or: .refused)
            }
        }

        func assemble(
            _ inputs: [Input<Sample>], clickState: Int64, releasing held: HeldContact?, on host: Host, using generator: inout some RandomNumberGenerator & Sendable,
            creating create: () throws(AutomationError) -> sending CGEventSource
        ) throws(AutomationError) -> sending InputTimeline {
            var owed: PendingReleases? = try held == nil ? PendingReleases(source: create()) : held?.release.take()
            let plan = Result { () throws(AutomationError) in
                let (source, holdsPen) = try (AutomationError.require(owed?.source, or: .refused), owed?.holdsPen)
                return try schedule(inputs, clickState: clickState, releasing: held, holdingPen: held == nil ? nil : holdsPen, on: host, from: source, using: &generator)
            }
            switch owed.take() {
            case nil: throw .refused
            case .some(let owed):
                switch plan {
                case .success(let plan): return InputTimeline(owed: owed, events: plan.events, partials: plan.partials, dwellAfterLastEvent: plan.dwell)
                case .failure(let error):
                    held?.release.restore(owed)
                    throw error
                }
            }
        }

        private func schedule(
            _ inputs: [Input<Sample>], clickState: Int64, releasing held: HeldContact?, holdingPen: Bool?, on host: Host, from source: CGEventSource, using generator: inout some RandomNumberGenerator
        ) throws(AutomationError) -> (events: [InputTimeline.TimedEvent], partials: [InputTimeline.Partial], dwell: Duration) {
            let timing = policy.inputTiming
            let chunks = try inputs.map { input throws(AutomationError) in
                let (events, stroke) = try input.timeline(
                    doubleClick: host.doubleClick, keyRepeat: host.keyRepeat, frame: { at throws(AutomationError) in try frame(at: at, among: host.displays) },
                    layout: { character, modifiers in host.keyboard.flatMap { maps in KeyboardLayout.strokes(for: character, holding: modifiers, on: maps) } }, clickState: clickState, using: &generator,
                    source: source, timing: timing, releasing: held?.stroke, holdingPen: input.contact.button == nil ? nil : holdingPen)
                let dwell = input.isStationaryHover && (input.modifiers.isEmpty || input.pacing.edge == .down) ? input.pacing.hold : .zero
                let lastClick = events.last { sample in sample.transition?.control.isButton == true }?.event.getIntegerValueField(.mouseEventClickState)
                let partial = input.owesRelease ? InputTimeline.Partial(contact: input.contact, stroke: stroke, modifiers: input.modifiers, clickState: lastClick ?? clickState) : nil
                return events.last.map { last in (partial: partial, events: events, dwell: dwell, end: last.offset + dwell) }
            }.compactMap(\.self)
            let shifts = chunks.dropLast().reductions(Duration.zero) { shift, chunk in shift + chunk.end + timing.textStrokeSpacing }
            let last = try AutomationError.require(chunks.last, or: .refused)
            try AutomationError.require((shifts.last ?? .zero) + last.end <= timing.replyLimit, .pastReplyDeadline(timing.replyLimit))
            let events = zip(chunks, shifts).flatMap { chunk, shift in
                chunk.events.map { sample in InputTimeline.TimedEvent(offset: shift + sample.offset, event: sample.event, transition: sample.transition) }
            }
            return (events, chunks.compactMap(\.partial), last.dwell)
        }

        private func frame(at: SIMD2<Double>, among displays: [Display]) throws(AutomationError) -> Duration {
            let shown = displays.filter { display in display.bounds.contains(CGPoint(x: at.x, y: at.y)) }
            return try AutomationError.require(shown.compactMap(\.refreshInterval).max(), or: shown.isEmpty ? .outsideDisplays : .absent)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Input {
    fileprivate var owesRelease: Bool {
        switch contact {
        case .button, .key, .text, .modifiers: pacing.edge == .down
        case .wheel(_, let unit): pacing.edge == .down && (unit == .pixel || !modifiers.isEmpty)
        case .hover: pacing.edge == .down && !modifiers.isEmpty
        }
    }
}

extension InputTimeline.Control {
    fileprivate var isButton: Bool {
        switch self {
        case .button: true
        case .key, .modifier, .wheel, .pen: false
        }
    }
}
