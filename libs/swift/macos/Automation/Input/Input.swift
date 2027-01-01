internal import Algorithms
internal import CasePaths
@unsafe @preconcurrency internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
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
    func timeline(
        doubleClick interval: Duration, keyRepeat: (delay: Duration, interval: Duration)?, frame: (SIMD2<Double>) throws(AutomationError) -> Duration, layout: (Character, Set<Modifier>) -> [Stroke]?,
        clickState first: Int64, using generator: inout some RandomNumberGenerator, source: CGEventSource? = nil, timing: ActionPolicy.InputTiming = .standard, releasing released: Stroke? = nil,
        holdingPen: Bool? = nil
    ) throws(AutomationError) -> (events: [InputTimeline.TimedEvent], partial: InputTimeline.Partial?) {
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
        let (travel, framed, least, cadence, strokes, spacing): (Double, [ActionStep.Sample], Int, Duration, [Stroke], Duration) =
            switch contact {
            case .button: (travelled, segments.isEmpty ? [] : path, max(segments.count, dragSteps), unhurried, [], .zero)
            case .hover: (travelled, segments.isEmpty ? [] : path, segments.count, unhurried, [], .zero)
            case .wheel(let by, _): (max(by.x.magnitude, by.y.magnitude), isPixelLift ? [] : path, 1, unhurried, [], .zero)
            case .key(let key): (0, [], 0, keyRepeat?.interval ?? .zero, try AutomationError.catching { try released.map { [$0] } ?? KeyChord(key, modifiers).strokes(on: layout) }, .zero)
            case .text(let text): (0, [], 0, keyRepeat?.interval ?? .zero, Stroke.typing(text), timing.textStrokeSpacing)
            case .modifiers: (0, [], 0, unhurried, [], .zero)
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
                    let share = button == nil ? linear : linear * linear * (3 - 2 * linear)
                    let pressure = pair.0.pressure.flatMap { start in pair.1.pressure.map { end in start + (end - start) * share } }
                    let tilt = pair.0.tilt.flatMap { start in pair.1.tilt.map { end in start + (end - start) * share } }
                    return ActionStep.Sample(at: pair.0.at + (pair.1.at - pair.0.at) * share, pressure: pressure, tilt: tilt)
                }
                return chain(interior, CollectionOfOne(pair.1))
            }
            points = Array(chain(path.prefix(1), traced))
        default: points = path
        }
        let shares: [SIMD2<Double>] =
            switch contact {
            case .wheel(let by, _) where !isPixelLift:
                (0...paced).lazy.map { index in (by * Double(index) / Double(paced)).rounded(.toNearestOrAwayFromZero) }.adjacentPairs().map { from, to in to - from }
            default: []
            }
        let generated = try schedule.enumerated().map { ordinal, press throws(AutomationError) -> [InputTimeline.TimedEvent] in
            let boundaryEdge = ordinal == boundary ? pacing.edge : nil
            switch contact {
            case .button, .hover:
                let (down, moved, up) = button?.eventTypes ?? (.mouseMoved, .mouseMoved, .mouseMoved)
                let held = button.map(InputTimeline.Control.button)
                let motion = (moved, held.map(InputTimeline.Transition.update))
                let (anchor, start) = boundaryEdge == .up && held != nil ? (points.dropLast(), motion) : (points[...], (down, held.map(InputTimeline.Transition.press)))
                let opening = anchor.prefix(1).lazy.map { (Duration.zero, $0, SIMD2<Double>.zero, start) }
                let moving = points.indexed().adjacentPairs().lazy.map { from, to in
                    let delta = to.element.at.rounded(.toNearestOrAwayFromZero) - from.element.at.rounded(.toNearestOrAwayFromZero)
                    return (step * to.index, to.element, delta, motion)
                }
                let last = held != nil && boundaryEdge != .down ? points.suffix(1) : []
                let closing = last.lazy.map { (length, $0, SIMD2<Double>.zero, (up, held.map(InputTimeline.Transition.release))) }
                let (mouse, marked) = (button?.cgMouseButton ?? .left, flags.union(.maskNonCoalesced))
                let clicked: [(CGEventField, Int64)] = button == nil ? [] : [(.mouseEventClickState, press.clickState)]
                return try chain(chain(opening, moving), closing).map { offset, sample, delta, action throws(AutomationError) -> InputTimeline.TimedEvent in
                    let (type, transition) = action
                    let (pressure, buttons): (Double, Int64) = type == up && held != nil ? (0, 0) : (sample.pressure ?? 1, 1)
                    let shifted: [(CGEventField, Int64)] = [(.mouseEventDeltaX, Int64(delta.x)), (.mouseEventDeltaY, Int64(delta.y))]
                    let pressed: [(CGEventField, Double)] = button == nil ? [] : [(.mouseEventPressure, pressure)]
                    let (pen, metrics): ([(CGEventField, Int64)], [(CGEventField, Double)]) =
                        sample.tilt.map { tilt in
                            (
                                [(.mouseEventSubtype, Int64(CGEventMouseSubtype.tabletPoint.rawValue)), (.tabletEventDeviceID, InputTimeline.tablet), (.tabletEventPointButtons, buttons)],
                                [(.tabletEventPointPressure, pressure), (.tabletEventTiltX, tilt.x), (.tabletEventTiltY, tilt.y)]
                            )
                        } ?? ([], [])
                    let made = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: sample.point, mouseButton: mouse)
                    return try InputTimeline.TimedEvent(
                        at: press.start + offset, transition, posting: made?.stamped(flags: marked, at: nil, integers: pen + shifted + clicked, doubles: pressed + metrics))
                }
            case .wheel(_, let unit):
                let turns = unit == .pixel && boundaryEdge == .up ? [] : shares
                let motion = turns.indexed().lazy.map { index, share in
                    let (phase, transition): (CGScrollPhase, InputTimeline.Transition) = index == 0 ? (.began, .press(.wheel)) : (.changed, .update(.wheel))
                    return (step * index, share, phase, transition)
                }
                let ending: [(Duration, SIMD2<Double>, CGScrollPhase, InputTimeline.Transition)] =
                    unit == .pixel && boundaryEdge != .down ? [(turns.isEmpty ? .zero : span, .zero, .ended, .release(.wheel))] : []
                return try chain(motion, ending).map { offset, share, phase, transition throws(AutomationError) -> InputTimeline.TimedEvent in
                    let (fields, action): ([(CGEventField, Int64)], InputTimeline.Transition?) = unit == .pixel ? ([(.scrollWheelEventScrollPhase, Int64(phase.rawValue))], transition) : ([], nil)
                    let made = CGEvent(scrollWheelEvent2Source: source, units: unit, wheelCount: 2, wheel1: Int32(share.y), wheel2: Int32(share.x), wheel3: 0)
                    return try InputTimeline.TimedEvent(at: press.start + offset, action, posting: made?.stamped(flags: flags, at: path.first?.at, integers: fields))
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
                    return try bracket(implied, holding: flags, around: struck + repeated + raised, edge: edge, source: source)
                }.flatMap(\.self)
            case .modifiers: return []
            }
        }.flatMap(\.self)
        func proximity(_ edge: ActionStep.Edge, at point: SIMD2<Double>?, offset: Duration) throws(AutomationError) -> InputTimeline.TimedEvent {
            let stamps: [(CGEventField, Int64)] = [(.tabletProximityEventEnterProximity, edge == .down ? 1 : 0)] + InputTimeline.penProximity
            return try .init(at: offset, .init(.pen, edge), posting: CGEvent(source: source)?.stamped(flags: flags, at: point, as: .tabletProximity, integers: stamps))
        }
        let entered = try stylus && pacing.edge != .up ? [proximity(.down, at: path.first?.at, offset: .zero)] : []
        let left = try stylus && pacing.edge != .down ? [proximity(.up, at: path.last?.at, offset: generated.last?.offset ?? .zero)] : []
        let added = Modifier.allCases.filter { modifier in modifiers.contains(modifier) && !strokes.contains { $0.code == modifier.key.code } }.map(\.key)
        let events = try bracket(added, holding: [], around: entered + generated + left, edge: pacing.edge, source: source, releasingAfter: isStationaryHover ? lastStart + hold : .zero)
        let pending = pacing.edge == .down && (!modifiers.isEmpty || button != nil || contact.wheel?.unit == .pixel || !strokes.isEmpty)
        let partial = pending ? InputTimeline.Partial(contact: contact, stroke: strokes.last, modifiers: modifiers, clickState: schedule.last?.clickState ?? first) : nil
        return (events, partial)
    }

    private func bracket(
        _ added: [(code: CGKeyCode, flag: CGEventFlags)], holding base: CGEventFlags, around inner: [InputTimeline.TimedEvent], edge: ActionStep.Edge?, source: CGEventSource?,
        releasingAfter minimum: Duration = .zero
    ) throws(AutomationError) -> [InputTimeline.TimedEvent] {
        switch added.first {
        case nil: return inner
        case .some: break
        }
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
        _ code: CGKeyCode, _ edge: ActionStep.Edge, at offset: Duration, flags: CGEventFlags, source: CGEventSource?, text: Stroke.Text? = nil, repeating: Bool = false
    ) throws(AutomationError) -> InputTimeline.TimedEvent {
        let modifier: CGEventFlags? = Modifier.byCode[code]
        let control: InputTimeline.Control = modifier.map { _ in .modifier(code) } ?? .key(code)
        let made = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge == .down).map { (made: CGEvent) -> CGEvent in
            let active = modifier.map { flag in edge == .down ? flags.union(flag) : flags.releasing(code) } ?? flags
            let event = made.stamped(
                flags: ([CGEventType.keyDown, .keyUp].contains(made.type) ? made.flags.intersection(.fixed) : []).union(active), at: path.first?.at,
                integers: repeating ? [(.keyboardEventAutorepeat, 1)] : [])
            switch (code, text) {
            case (Key.unmappedCode, .unicode(let unicode)):
                let units = Array(unicode.utf16)
                unsafe event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            default: ()
            }
            return event
        }
        return try InputTimeline.TimedEvent(at: offset, .init(control, repeating ? nil : edge), posting: made)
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

        fileprivate func release(from event: CGEvent, source: CGEventSource) -> CGEvent? {
            let (point, flags) = (SIMD2(Double(event.location.x), Double(event.location.y)), event.flags)
            switch self {
            case .key(let code): return CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.stamped(flags: flags, at: point)
            case .modifier(let code): return CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.stamped(flags: flags, at: point, as: .flagsChanged)
            case .button(let button):
                return event.copy()?.stamped(
                    flags: flags, at: point, as: button.eventTypes.up, integers: [(.mouseEventDeltaX, 0), (.mouseEventDeltaY, 0), (.tabletEventPointButtons, 0)],
                    doubles: [(.mouseEventPressure, 0), (.tabletEventPointPressure, 0)])
            case .wheel:
                return CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)?.stamped(
                    flags: flags, at: point, integers: [(.scrollWheelEventScrollPhase, Int64(CGScrollPhase.cancelled.rawValue))])
            case .pen: return event.copy()?.stamped(flags: flags, at: point, integers: [(.tabletProximityEventEnterProximity, 0)])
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

extension InputTimeline {
    fileprivate static let tablet: Int64 = 1

    fileprivate static let penProximity: [(CGEventField, Int64)] = [
        (.tabletProximityEventPointerType, Int64(NX_TABLET_POINTER_PEN)), (.tabletProximityEventDeviceID, tablet),
        (
            .tabletProximityEventCapabilityMask,
            Int64(NX_TABLET_CAPABILITY_ABSXMASK | NX_TABLET_CAPABILITY_ABSYMASK | NX_TABLET_CAPABILITY_PRESSUREMASK | NX_TABLET_CAPABILITY_TILTXMASK | NX_TABLET_CAPABILITY_TILTYMASK)
        )
    ]
}

extension InputTimeline.TimedEvent {
    fileprivate init(at offset: Duration, _ transition: InputTimeline.Transition?, posting event: CGEvent?) throws(AutomationError) {
        self.init(offset: offset, event: try AutomationError.require(event, or: .refused), transition: transition)
    }
}

struct PendingReleases: ~Copyable {
    let source: CGEventSource
    private var terminals: OrderedDictionary<InputTimeline.Control, (stamp: Int64, event: CGEvent)> = [:]
    private var flags: CGEventFlags = []

    init(source: CGEventSource) { self.source = source }

    var isEmpty: Bool { terminals.isEmpty }
    var holdsPen: Bool { terminals[.pen] != nil }

    func terminal(after transition: InputTimeline.Transition?, posting event: CGEvent, stamp: Int64) throws(AutomationError) -> (stamp: Int64, event: CGEvent)? {
        let control: InputTimeline.Control? =
            switch transition {
            case .press(let control)?: control
            case .update(let control)? where terminals[control] != nil: control
            case .update?, .release?, nil: nil
            }
        return try control.map { control throws(AutomationError) in (stamp, try AutomationError.require(control.release(from: event, source: source), or: .refused)) }
    }

    mutating func commit(_ transition: InputTimeline.Transition?, _ event: CGEvent, owing terminal: (stamp: Int64, event: CGEvent)?) {
        switch transition {
        case let transition?: terminals[transition.control] = terminal
        case nil: ()
        }
        terminals[.pen]?.event.location = event.location
        flags = event.flags
    }

    mutating func drain(delivering deliver: (CGEvent, Int64) throws(AutomationError) -> Void) -> [AutomationError] {
        let owed = exchange(&terminals, with: [:]).elements.reversed()
        let lowered = owed.lazy.reductions(flags) { held, terminal in terminal.key.code.map(held.releasing) ?? held }.dropFirst()
        return zip(owed.lazy.map(\.value), lowered).compactMap { terminal, flags in
            terminal.event.flags = flags.union(terminal.event.flags.intersection(.fixed))
            return AutomationError.failure { () throws(AutomationError) in try deliver(terminal.event, terminal.stamp) }
        }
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
    fileprivate static let fixed: Self = [.maskHelp, .maskSecondaryFn, .maskNumericPad]

    fileprivate func releasing(_ code: CGKeyCode) -> Self {
        let family = Modifier.allCases.first { modifier in modifier.key.code == code || modifier.rightKey?.code == code }
        return family.map { modifier in
            let remaining = subtracting((Modifier.byCode[code] ?? []).subtracting(modifier.flag))
            return remaining.isDisjoint(with: modifier.sides) ? remaining.subtracting(modifier.flag) : remaining
        } ?? self
    }
}

extension CGEvent {
    fileprivate func stamped(flags: CGEventFlags, at point: SIMD2<Double>?, as kind: CGEventType? = nil, integers: [(CGEventField, Int64)] = [], doubles: [(CGEventField, Double)] = []) -> CGEvent {
        self.flags = flags
        location = point.map { at in CGPoint(x: at.x, y: at.y) } ?? location
        type = kind ?? type
        integers.forEach { field, value in setIntegerValueField(field, value: value) }
        doubles.forEach { field, value in setDoubleValueField(field, value: value) }
        return self
    }
}
