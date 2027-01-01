internal import Algorithms
internal import CasePaths
@unsafe @preconcurrency internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Synchronization
internal import WindowServer
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GESTURES]

struct Input<Point: Hashable & Sendable>: Hashable, Sendable {
    let contact: InputContact
    let path: [Point]
    let modifiers: Set<Modifier>
    let pacing: ActionStep.Pacing

    init(_ contact: InputContact, along path: [Point] = [], modifiers: Set<Modifier> = [], pacing: ActionStep.Pacing = .once) {
        (self.contact, self.path, self.modifiers, self.pacing) = (contact, path, modifiers, pacing)
    }

    var isStationaryHover: Bool { contact == .hover && path.count == 1 }
    var isPixelLift: Bool { contact.wheel?.unit == .pixel && pacing.edge == .up && pacing.count == 1 }

    func along<Aimed: Hashable & Sendable>(_ path: [Aimed]) -> Input<Aimed> { Input<Aimed>(contact, along: path, modifiers: modifiers, pacing: pacing) }
}

extension Input<ActionStep.PointerTarget> {
    var description: String {
        let pen = path.contains { $0.point?.usesPen == true }
        let lead = path.count > 1 ? "from" : "at"
        let (gesture, times): (String, Int) =
            switch (contact, pacing.edge) {
            case (_, let edge?): ("\(contact) \(edge.rawValue)", pacing.count)
            case (.button, nil) where path.count > 1 && pen: ("pen stroke", 1)
            case (.button, nil) where path.count > 1: ("\(contact) drag", 1)
            case (.button, nil) where pacing.count == 2: ("\(contact) double click", 1)
            case (.button, nil): ("\(contact) click", pacing.count)
            case (.hover, nil), (.wheel, nil), (.key, nil), (.text, nil), (.modifiers, nil): ("\(contact)", pacing.count)
            }
        let parts: [String?] = [
            gesture, modifiers.isEmpty ? nil : "+\(Modifier.allCases.filter(modifiers.contains).map(\.rawValue).joined(separator: "+"))", path.first?.point.map { sample in "\(lead) \(sample)" },
            path.dropFirst().last?.point.map { sample in "to \(sample)" }, times > 1 ? "x\(times)" : nil
        ]
        return parts.compactMap(\.self).joined(separator: " ")
    }
}

extension Input<ActionStep.Sample> {
    var framed: [ActionStep.Sample] {
        switch contact {
        case .button, .hover: path.count > 1 ? path : []
        case .wheel: isPixelLift ? [] : path
        case .key, .text, .modifiers: []
        }
    }

    func timeline(
        doubleClick interval: Duration, keyRepeat: (delay: Duration, interval: Duration)?, frame: (SIMD2<Double>) throws(AutomationError) -> Duration, layout: (Character, Set<Modifier>) -> [Stroke]?,
        clickState first: Int64, using generator: inout some RandomNumberGenerator, source: CGEventSource? = CGEventSource(stateID: .privateState), timing: ActionPolicy.InputTiming = .standard,
        releasing released: Stroke? = nil, holdingPen: Bool? = nil
    ) throws(AutomationError) -> (events: [InputTimeline.TimedEvent], partial: InputTimeline.Partial?) {
        let source = try AutomationError.require(source, or: .refused)
        let stylus = holdingPen ?? (path.first?.usesPen == true)
        try AutomationError.require(stylus || !path.contains(where: \.usesPen), .refused)
        let path = stylus ? path.map { point in ActionStep.Sample(at: point.at, pressure: point.pressure ?? 1, tilt: point.tilt ?? .zero) } : path
        let hold = pacing.hold
        let segments = path.adjacentPairs()
        let walked = segments.isEmpty ? [] : segments.reductions(0.0) { distance, pair in distance + simd_distance(pair.0.at, pair.1.at) }
        let travelled = walked.last ?? 0
        let unhurried = min(interval / max(1, timing.clicksPerInterval), timing.maximumCadence)
        let dragSteps =
            switch (hold, travelled, timing.dragStepPoints) {
            case (.zero, let distance, let step) where distance > 0 && step > 0:
                Int(exactly: min(max((distance / step).rounded(.up), Double(timing.dragStepRange.lowerBound)), Double(timing.dragStepRange.upperBound))) ?? timing.dragStepRange.upperBound
            default: 0
            }
        let (travel, least, cadence, strokes, spacing): (Double, Int, Duration, [Stroke], Duration) =
            switch contact {
            case .button: (travelled, max(segments.count, dragSteps), unhurried, [], .zero)
            case .hover: (travelled, segments.count, unhurried, [], .zero)
            case .wheel(let by, _): (max(by.x.magnitude, by.y.magnitude), 1, unhurried, [], .zero)
            case .key(let key): (0, 0, keyRepeat?.interval ?? .zero, try AutomationError.catching { try released.map { [$0] } ?? KeyChord(key, modifiers).strokes(on: layout) }, .zero)
            case .text(let text): (0, 0, keyRepeat?.interval ?? .zero, Stroke.typing(text), timing.textStrokeSpacing)
            case .modifiers: (0, 0, unhurried, [], .zero)
            }
        let refresh = try framed.map { sample throws(AutomationError) in try frame(sample.at) }.max() ?? .zero
        let reach = Int(exactly: (refresh > .zero ? min(hold / refresh, travel.rounded()) : 0).rounded(.down)) ?? 0
        let paced = max(least, reach)
        let span = max(hold, refresh * paced)
        let button = contact.button
        let length = max(span, spacing * max(strokes.count - 1, 0)) + (button == nil ? .zero : refresh)
        let step = span / max(paced, 1)
        let every = pacing.every ?? max(length, cadence)
        let schedule = (1..<pacing.count).reductions((start: Duration.zero, clickState: first)) { prior, _ in
            let jitter = pacing.jitter == .zero ? .zero : pacing.jitter * Double.random(in: -1...1, using: &generator)
            let delta = max(every + jitter, length)
            return (prior.start + delta, delta < interval ? prior.clickState + 1 : 1)
        }
        let lastStart = schedule.last?.start ?? .zero
        try AutomationError.require(lastStart + length <= timing.replyLimit, .pastReplyDeadline(timing.replyLimit))
        let boundary = pacing.edge == .up ? schedule.startIndex : schedule.count - 1
        let flags = CGEventFlags(modifiers.map(\.key.flag))
        let repeatable = strokes.last.map { stroke in Modifier.byCode[stroke.code] == nil && stroke.code != Key.Special.capsLock.codes.key } == true
        let repeating: [Duration] =
            (contact.key != nil && repeatable ? keyRepeat : nil).map { held in sequence(first: held.delay) { offset in offset + held.interval }.prefix { offset in offset <= hold } } ?? []
        let points: [ActionStep.Sample]
        switch paced - segments.count {
        case let extra where extra > 0 && !segments.isEmpty:
            let ends = walked.enumerated().map { index, distance in
                let fraction = travelled > 0 ? distance / travelled : Double(index) / Double(segments.count)
                return index + Int((Double(extra) * fraction).rounded())
            }
            let traced = zip(segments, ends.adjacentPairs()).lazy.flatMap { pair, bounds in
                let steps = bounds.1 - bounds.0
                let interior = (1..<steps).lazy.map { move in
                    let linear = Double(move) / Double(steps)
                    let share = button == nil ? linear : simd_smoothstep(0, 1, linear)
                    let weight = SIMD2(repeating: share)
                    let pressure = pair.0.pressure.flatMap { start in pair.1.pressure.map { simd_mix(start, $0, share) } }
                    let tilt = pair.0.tilt.flatMap { start in pair.1.tilt.map { simd_mix(start, $0, weight) } }
                    return ActionStep.Sample(at: simd_mix(pair.0.at, pair.1.at, weight), pressure: pressure, tilt: tilt)
                }
                return chain(interior, CollectionOfOne(pair.1))
            }
            points = Array(chain(path.prefix(1), traced))
        default: points = path
        }
        let shares: [SIMD2<Int64>]
        switch contact {
        case .wheel(let by, let unit) where !isPixelLift:
            let pixels = (Double(Int16.max) * source.pixelsPerLine).rounded(.down)
            let capacity = min(pixels, Double(sign: .plus, exponent: Float.significandBitCount + 1, significand: 1))
            let ticks = unit == .pixel ? max(paced, Int(exactly: (travel.rounded() / capacity).rounded(.up)) ?? paced) : paced
            let total = by.rounded(.toNearestOrAwayFromZero)
            let positions = (0...ticks).lazy.map { index in (total * Double(index) / Double(ticks)).rounded(.toNearestOrAwayFromZero) }
            shares = positions.adjacentPairs().map { from, to in SIMD2<Int64>(to - from) }
        default: shares = []
        }
        let generated = try schedule.enumerated().map { ordinal, press throws(AutomationError) -> [InputTimeline.TimedEvent] in
            let boundaryEdge = ordinal == boundary ? pacing.edge : nil
            switch contact {
            case .button, .hover:
                let (down, moved, up) = button?.eventTypes ?? (.mouseMoved, .mouseMoved, .mouseMoved)
                let held = button.map(InputTimeline.Control.button)
                let motion = (moved, held.map(InputTimeline.Transition.update))
                let (anchor, start) = boundaryEdge == .up && held != nil ? (points.dropLast(), motion) : (points[...], (down, held.map(InputTimeline.Transition.press)))
                let opening = anchor.prefix(1).lazy.map { (Duration.zero, $0, $0.at, start) }
                let moving = points.indexed().adjacentPairs().lazy.map { from, to in (step * to.index, to.element, from.element.at, motion) }
                let last = held != nil && boundaryEdge != .down ? points.suffix(1) : []
                let closing = last.lazy.map { (length, $0, $0.at, (up, held.map(InputTimeline.Transition.release))) }
                let (mouse, marked) = (button?.cgMouseButton ?? .left, flags.union(.maskNonCoalesced))
                return try chain(chain(opening, moving), closing).map { offset, sample, origin, action throws(AutomationError) -> InputTimeline.TimedEvent in
                    let (type, transition) = action
                    let event = try AutomationError.require(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: sample.point, mouseButton: mouse), or: .refused)
                    switch button {
                    case nil: break
                    case let button?:
                        let lifting = transition?.is(\.release) == true
                        let pressure = lifting ? 0 : sample.pressure ?? 1
                        switch sample.tilt {
                        case nil: break
                        case let tilt?:
                            event.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
                            event.setIntegerValueField(.tabletEventDeviceID, value: InputTimeline.tablet)
                            event.setIntegerValueField(.tabletEventPointButtons, value: lifting ? 0 : Int64(MouseButton.Mask(button).rawValue))
                            event.setDoubleValueField(.tabletEventPointPressure, value: pressure)
                            event.setDoubleValueField(.tabletEventTiltX, value: tilt.x)
                            event.setDoubleValueField(.tabletEventTiltY, value: tilt.y)
                        }
                        event.setIntegerValueField(.mouseEventClickState, value: press.clickState)
                        event.setDoubleValueField(.mouseEventPressure, value: pressure)
                    }
                    event.flags = marked
                    event.setPointerMovement(from: origin, to: sample.at)
                    return .init(offset: press.start + offset, event: event, transition: transition)
                }
            case .wheel(_, let unit):
                let turns = unit == .pixel && boundaryEdge == .up ? [] : shares
                let tick = span / max(turns.count, 1)
                let motion = turns.indexed().lazy.map { index, share in
                    let (phase, transition): (CGScrollPhase, InputTimeline.Transition) = index == 0 ? (.began, .press(.wheel)) : (.changed, .update(.wheel))
                    return (tick * index, share, phase, transition)
                }
                let ending: [(Duration, SIMD2<Int64>, CGScrollPhase, InputTimeline.Transition)] =
                    unit == .pixel && boundaryEdge != .down ? [(turns.isEmpty ? .zero : span, .zero, .ended, .release(.wheel))] : []
                let point = try AutomationError.require(path.first?.point, or: .refused)
                return try chain(motion, ending).map { offset, share, phase, transition throws(AutomationError) -> InputTimeline.TimedEvent in
                    let event = try CGEvent.scroll(share, unit: unit, phase: phase, at: point, flags: flags, source: source)
                    return .init(offset: press.start + offset, event: event, transition: unit == .pixel ? transition : nil)
                }
            case .key, .text:
                return try strokes.indices.suffix(boundaryEdge == .up ? 1 : strokes.count).map { order throws(AutomationError) -> [InputTimeline.TimedEvent] in
                    let stroke = strokes[order]
                    let pressed = press.start + spacing * order
                    let finalStroke = order == strokes.indices.last
                    let edge = finalStroke ? boundaryEdge : nil
                    let lifted = finalStroke ? max(pressed, press.start + hold) : pressed
                    let implied = stroke.impliedModifiers(holding: flags)
                    let marked = stroke.flags.union(flags).union(CGEventFlags(implied.map(\.flag)))
                    let struck: [InputTimeline.TimedEvent] = try edge != .up ? [keyboard(stroke.code, .down, at: pressed, flags: marked, source: source, text: stroke.text)] : []
                    let repeated: [InputTimeline.TimedEvent] = try (finalStroke && edge != .up ? repeating : []).map { offset throws(AutomationError) -> InputTimeline.TimedEvent in
                        try keyboard(stroke.code, .down, at: pressed + offset, flags: marked, source: source, text: stroke.text, repeating: true)
                    }
                    let raised: [InputTimeline.TimedEvent] = try edge != .down ? [keyboard(stroke.code, .up, at: lifted, flags: marked, source: source)] : []
                    let events = struck + repeated + raised
                    return try implied.isEmpty ? events : bracket(implied, holding: flags, around: events, edge: edge, source: source)
                }.flatMap(\.self)
            case .modifiers: return []
            }
        }.flatMap(\.self)
        func proximity(_ edge: ActionStep.Edge, at point: CGPoint?, offset: Duration) throws(AutomationError) -> InputTimeline.TimedEvent {
            let event = try AutomationError.require(CGEvent(source: source), or: .refused)
            event.type = .tabletProximity
            event.flags = flags
            event.location = try AutomationError.require(point, or: .refused)
            event.setIntegerValueField(.tabletProximityEventEnterProximity, value: edge == .down ? 1 : 0)
            event.setIntegerValueField(.tabletProximityEventPointerType, value: Int64(NX_TABLET_POINTER_PEN))
            event.setIntegerValueField(.tabletProximityEventDeviceID, value: InputTimeline.tablet)
            event.setIntegerValueField(
                .tabletProximityEventCapabilityMask,
                value: Int64(NX_TABLET_CAPABILITY_ABSXMASK | NX_TABLET_CAPABILITY_ABSYMASK | NX_TABLET_CAPABILITY_PRESSUREMASK | NX_TABLET_CAPABILITY_TILTXMASK | NX_TABLET_CAPABILITY_TILTYMASK))
            return .init(offset: offset, event: event, transition: .init(.pen, edge))
        }
        let entered = try stylus && pacing.edge != .up ? [proximity(.down, at: path.first?.point, offset: .zero)] : []
        let left = try stylus && pacing.edge != .down ? [proximity(.up, at: path.last?.point, offset: generated.last?.offset ?? .zero)] : []
        let inner = entered + generated + left
        let events =
            try modifiers.isEmpty
            ? inner
            : bracket(
                Modifier.allCases.filter { modifier in modifiers.contains(modifier) && !strokes.contains { $0.code == modifier.key.code } }.map(\.key), holding: [], around: inner, edge: pacing.edge,
                source: source, releasingAfter: isStationaryHover ? lastStart + hold : .zero)
        let pending = pacing.edge == .down && (!modifiers.isEmpty || button != nil || contact.wheel?.unit == .pixel || !strokes.isEmpty)
        let partial = pending ? InputTimeline.Partial(contact: contact, stroke: strokes.last, modifiers: modifiers, clickState: schedule.last?.clickState ?? first) : nil
        return (events, partial)
    }

    private func bracket(
        _ added: [(code: CGKeyCode, flag: CGEventFlags)], holding base: CGEventFlags, around inner: [InputTimeline.TimedEvent], edge: ActionStep.Edge?, source: CGEventSource,
        releasingAfter minimum: Duration = .zero
    ) throws(AutomationError) -> [InputTimeline.TimedEvent] {
        let flags = added.reductions(base) { held, modifier in held.union(modifier.flag) }
        let pressed: [InputTimeline.TimedEvent] =
            try edge != .up
            ? zip(added, flags.dropFirst()).map { modifier, held throws(AutomationError) -> InputTimeline.TimedEvent in
                try keyboard(modifier.code, .down, at: inner.first?.offset ?? .zero, flags: held, source: source)
            } : []
        let released: [InputTimeline.TimedEvent] =
            try edge != .down
            ? zip(added.reversed(), flags.dropLast().reversed()).map { modifier, held throws(AutomationError) -> InputTimeline.TimedEvent in
                try keyboard(modifier.code, .up, at: max(minimum, inner.last?.offset ?? pacing.hold), flags: held, source: source)
            } : []
        return pressed + inner + released
    }

    private func keyboard(
        _ code: CGKeyCode, _ edge: ActionStep.Edge, at offset: Duration, flags: CGEventFlags, source: CGEventSource, text: Stroke.Text? = nil, repeating: Bool = false
    ) throws(AutomationError) -> InputTimeline.TimedEvent {
        let (event, control) = try CGEvent.key(code, edge, at: edge == .down ? path.first?.point : path.last?.point, flags: flags, source: source)
        switch (code, text) {
        case (Key.unmappedCode, .unicode(let unicode)):
            let units = Array(unicode.utf16)
            unsafe event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        default: ()
        }
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeating ? 1 : 0)
        return .init(offset: offset, event: event, transition: .init(control, repeating ? nil : edge))
    }
}

@CasePathable @dynamicMemberLookup enum InputContact: Hashable, Sendable, CustomStringConvertible {
    case button(MouseButton)
    case hover
    case wheel(by: SIMD2<Double>, unit: CGScrollEventUnit)
    case key(Key)
    case text(String)
    case modifiers

    var isKeyboard: Bool { self.key != nil || self.text != nil || self == .modifiers }

    var description: String {
        switch self {
        case .button(.left): "left button"
        case .button(.right): "right button"
        case .button(.center): "middle button"
        case .button(let button): "button \(button.rawValue)"
        case .hover: "hover"
        case .wheel(let by, let unit): "scroll \(by.coordinates) \(unit == .line ? "lines" : "pixels")"
        case .key(.special(let special)): "key \(special.rawValue)"
        case .key(.character(let character)): "key \(String(character).debugDescription)"
        case .key(.code(let code)): "key code \(code)"
        case .text(let text): "text \(text.debugDescription)"
        case .modifiers: "modifier hold"
        }
    }
}

// --- [EVENTS]

struct InputTimeline: ~Copyable {
    fileprivate static let tablet: Int64 = 1

    enum Control: Hashable, Sendable {
        case key(CGKeyCode)
        case modifier(CGKeyCode)
        case button(MouseButton)
        case wheel
        case pen

        var code: CGKeyCode? {
            switch self {
            case .key(let code), .modifier(let code): code
            case .button, .wheel, .pen: nil
            }
        }

        fileprivate func release(from event: CGEvent, source: CGEventSource) throws(AutomationError) -> CGEvent {
            switch self {
            case .key(let code), .modifier(let code): return try CGEvent.key(code, .up, at: event.location, flags: event.flags, source: source).event
            case .button(let button):
                let release = try AutomationError.require(event.copy(), or: .refused)
                release.type = button.eventTypes.up
                release.setPointerMovement(from: .zero, to: .zero)
                release.setDoubleValueField(.mouseEventPressure, value: 0)
                release.setIntegerValueField(.tabletEventPointButtons, value: 0)
                release.setDoubleValueField(.tabletEventPointPressure, value: 0)
                return release
            case .wheel: return try CGEvent.scroll(.zero, unit: .pixel, phase: .cancelled, at: event.location, flags: event.flags, source: source)
            case .pen:
                let release = try AutomationError.require(event.copy(), or: .refused)
                release.setIntegerValueField(.tabletProximityEventEnterProximity, value: 0)
                return release
            }
        }
    }

    @CasePathable enum Transition {
        case press(Control)
        case update(Control)
        case release(Control)

        var control: Control {
            switch self {
            case .press(let control), .update(let control), .release(let control): control
            }
        }

        var pressedButton: CGMouseButton? {
            switch self {
            case .press(.button(let button)): button.cgMouseButton
            default: nil
            }
        }

        init(_ control: Control, _ edge: ActionStep.Edge?) {
            self =
                switch edge {
                case .down?: .press(control)
                case .up?: .release(control)
                case nil: .update(control)
                }
        }
    }

    struct Partial: Sendable {
        let contact: InputContact
        let stroke: Stroke?
        let modifiers: Set<Modifier>
        let clickState: Int64
    }

    struct TimedEvent {
        let offset: Duration
        let event: CGEvent
        let transition: Transition?
    }

    let owed: PendingReleases
    let events: [TimedEvent]
    let partials: [Partial]
    let dwellAfterLastEvent: Duration
}

struct PendingReleases: ~Copyable {
    private static let mouseNumber = Atomic<Int64>(0)

    let source: CGEventSource
    private var terminals: OrderedDictionary<InputTimeline.Control, CGEvent> = [:]

    init(source: CGEventSource) { self.source = source }

    var isEmpty: Bool { terminals.isEmpty }
    var holdsPen: Bool { terminals[.pen] != nil }

    mutating func post(_ event: CGEvent, transition: InputTimeline.Transition?, delivering deliver: (CGEvent) throws(AutomationError) -> Void) throws(AutomationError) {
        switch transition {
        case nil: try deliver(event)
        case let transition?:
            let control = transition.control
            let prior = terminals[control]
            switch (transition, prior) {
            case (.press(.button), _): event.setIntegerValueField(.mouseEventNumber, value: Self.mouseNumber.wrappingAdd(1, ordering: .relaxed).newValue)
            case (.update(.button), let prior?), (.release(.button), let prior?): event.setIntegerValueField(.mouseEventNumber, value: prior.getIntegerValueField(.mouseEventNumber))
            default: break
            }
            let terminal: CGEvent? =
                switch transition {
                case .press: try control.release(from: event, source: source)
                case .update(.button) where prior != nil: try control.release(from: event, source: source)
                case .update: prior
                case .release: nil
                }
            try deliver(event)
            terminals[control] = terminal
            terminals[.pen]?.location = event.location
        }
    }

    mutating func drain(delivering deliver: (CGEvent) throws(AutomationError) -> Void) -> [AutomationError] {
        withTaskCancellationShield { exchange(&terminals, with: [:]).values.reversed().compactMap { event in AutomationError.failure { () throws(AutomationError) in try deliver(event) } } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD2 where Scalar == Double { var coordinates: String { "\(x.formatted(.roundTripping)),\(y.formatted(.roundTripping))" } }

extension Stroke {
    fileprivate func impliedModifiers(holding held: CGEventFlags) -> [(code: CGKeyCode, flag: CGEventFlags)] {
        Modifier.allCases.flatMap { modifier -> [(code: CGKeyCode, flag: CGEventFlags)] in
            let keys = [modifier.key, modifier.rightKey].compactMap(\.self)
            let stated = keys.filter { key in !flags.isDisjoint(with: key.flag.subtracting(modifier.flag)) }
            let isSatisfied = flags.isDisjoint(with: modifier.flag) || keys.contains { key in held.contains(key.flag) }
            let chosen = !stated.isEmpty ? stated : isSatisfied ? [] : [modifier.key]
            return chosen.filter { key in !held.contains(key.flag) && key.code != code }
        }
    }
}

extension CGEventFlags {
    fileprivate func releasing(_ code: CGKeyCode) -> Self {
        let family = Modifier.allCases.first { modifier in modifier.key.code == code || modifier.rightKey?.code == code }
        return family.map { modifier in
            let remaining = subtracting((Modifier.byCode[code] ?? []).subtracting(modifier.flag))
            return remaining.isDisjoint(with: modifier.sides) ? remaining.subtracting(modifier.flag) : remaining
        } ?? self
    }
}

extension CGEvent {
    fileprivate func setPointerMovement(from origin: SIMD2<Double>, to destination: SIMD2<Double>) {
        let delta = destination.rounded(.toNearestOrAwayFromZero) - origin.rounded(.toNearestOrAwayFromZero)
        let motion = destination - origin
        setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x))
        setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y))
        setDoubleValueField(.eventUnacceleratedPointerMovementX, value: motion.x)
        setDoubleValueField(.eventUnacceleratedPointerMovementY, value: motion.y)
    }

    fileprivate static func key(
        _ code: CGKeyCode, _ edge: ActionStep.Edge, at point: CGPoint?, flags: CGEventFlags, source: CGEventSource
    ) throws(AutomationError) -> (event: CGEvent, control: InputTimeline.Control) {
        let event = try AutomationError.require(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge == .down), or: .refused)
        switch Modifier.byCode[code] {
        case let flag?:
            event.location = point ?? event.location
            event.flags = edge == .down ? flags.union(flag) : flags.releasing(code)
            return (event, .modifier(code))
        case nil:
            let intrinsic = event.flags.intersection([.maskHelp, .maskSecondaryFn, .maskNumericPad])
            event.flags = event.type == .flagsChanged ? flags : flags.union(intrinsic)
            return (event, .key(code))
        }
    }

    fileprivate static func scroll(
        _ delta: SIMD2<Int64>, unit: CGScrollEventUnit, phase: CGScrollPhase, at point: CGPoint, flags: CGEventFlags, source: CGEventSource
    ) throws(AutomationError) -> CGEvent {
        switch unit {
        case .pixel: return try AutomationError.catching { try source.scrollWheel(delta, phase: .direct(phase), at: point, flags: flags) }
        case .line:
            let made = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: UInt32(SIMD2<Int64>.scalarCount), wheel1: Int32(delta.y), wheel2: Int32(delta.x), wheel3: 0)
            let event = try AutomationError.require(made, or: .refused)
            event.location = point
            event.flags = flags
            return event
        @unknown default: throw .refused
        }
    }
}
