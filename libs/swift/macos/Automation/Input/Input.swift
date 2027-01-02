internal import AccessibilityControl
internal import Algorithms
internal import CasePaths
@unsafe @preconcurrency internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GESTURES]

struct Input<Point: Hashable & Sendable>: Hashable, Sendable {
    let contact: InputContact
    let path: [Point]
    let modifiers: Set<Modifier>
    let timing: ActionStep.PressTiming
    let stylus: ActionStep.Stylus

    init(_ contact: InputContact, along path: [Point] = [], modifiers: Set<Modifier> = [], timing: ActionStep.PressTiming = .once, stylus: ActionStep.Stylus = .init()) {
        (self.contact, self.path, self.modifiers, self.timing, self.stylus) = (contact, path, modifiers, timing, stylus)
    }

    var isStationaryHover: Bool { contact == .hover && path.count == 1 }
    var isPixelLift: Bool { contact.wheel?.unit == .pixel && timing.edge == .up && timing.count == 1 }

    func along<Target: Hashable & Sendable>(_ path: [Target]) -> Input<Target> { Input<Target>(contact, along: path, modifiers: modifiers, timing: timing, stylus: stylus) }
}

extension Input<ActionStep.PointerTarget> {
    var description: String {
        let pen = path.contains { $0.point?.usesPen == true }
        let lead = path.count > 1 ? "from" : "at"
        let (gesture, times): (String, Int) =
            switch (contact, timing.edge) {
            case (_, let edge?): ("\(contact) \(edge.rawValue)", timing.count)
            case (.button, nil) where path.count > 1: (pen ? "pen stroke" : "\(contact) drag", timing.count)
            case (.button, nil) where timing.count == 2: ("\(contact) double click", 1)
            case (.button, nil): ("\(contact) click", timing.count)
            case (.hover, nil), (.wheel, nil), (.key, nil), (.text, nil), (.modifiers, nil): ("\(contact)", timing.count)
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
        clickState first: Int64, using generator: inout some RandomNumberGenerator, source: CGEventSource? = CGEventSource(stateID: .privateState), policy: ActionPolicy.InputTiming = .standard,
        releasing released: Stroke? = nil, holdingPen: Bool? = nil
    ) throws(AutomationError) -> (events: [InputTimeline.TimedEvent], partial: InputTimeline.Partial?) {
        let source = try AutomationError.require(source, or: .refused)
        let button = contact.button
        let usesPen = holdingPen ?? (path.first?.usesPen == true)
        try AutomationError.require(usesPen || !path.contains(where: \.usesPen), .refused)
        let path = usesPen ? path.map { point in point.touching(at: button == nil ? 0 : 1) } : path
        let hold = timing.hold
        let segments = path.adjacentPairs()
        let walked = segments.isEmpty ? [] : segments.reductions(0.0) { distance, pair in distance + simd_distance(pair.0.at, pair.1.at) }
        let travelled = walked.last ?? 0
        let unhurried = min(interval / max(1, policy.clicksPerInterval), policy.maximumCadence)
        let dragged = policy.dragStepPoints > 0 && hold == .zero && travelled > 0 ? (travelled / policy.dragStepPoints).rounded(.up) : 0
        let dragSteps = dragged == 0 ? 0 : Int(exactly: dragged).map { steps in min(max(steps, policy.dragStepRange.lowerBound), policy.dragStepRange.upperBound) } ?? policy.dragStepRange.upperBound
        let (travel, least, cadence, strokes, spacing): (Double, Int, Duration, [Stroke], Duration) =
            switch contact {
            case .button: (travelled, max(segments.count, dragSteps), unhurried, [], .zero)
            case .hover: (travelled, segments.count, unhurried, [], .zero)
            case .wheel(let by, _): (simd_reduce_max(abs(by)), 1, unhurried, [], .zero)
            case .key(let key): (0, 0, keyRepeat?.interval ?? .zero, try AutomationError.catching { try released.map { [$0] } ?? KeyChord(key, modifiers).strokes(on: layout) }, .zero)
            case .text(let text): (0, 0, keyRepeat?.interval ?? .zero, Stroke.typing(text), policy.textStrokeSpacing)
            case .modifiers: (0, 0, unhurried, [], .zero)
            }
        let refresh = try framed.map { sample throws(AutomationError) in try frame(sample.at) }.max() ?? .zero
        let reach = Int(exactly: (refresh > .zero ? min(hold / refresh, travel.rounded()) : 0).rounded(.down)) ?? 0
        let paced = max(least, reach)
        let span = max(hold, refresh * paced)
        let length = max(span, spacing * max(strokes.count - 1, 0)) + (button == nil ? .zero : refresh)
        let step = span / max(paced, 1)
        let every = timing.every ?? max(length, cadence)
        let schedule = (1..<timing.count).reductions((start: Duration.zero, clickState: first)) { prior, _ in
            let jitter = timing.jitter == .zero ? .zero : timing.jitter * Double.random(in: -1...1, using: &generator)
            let delta = max(every + jitter, length)
            return (prior.start + delta, delta < interval ? prior.clickState + 1 : 1)
        }
        let lastStart = schedule.last?.start ?? .zero
        try AutomationError.require(lastStart + length <= policy.replyLimit, .pastReplyDeadline(policy.replyLimit))
        let boundary = timing.edge == .up ? schedule.startIndex : schedule.count - 1
        let flags = CGEventFlags(modifiers.map(\.key.flag))
        let repeatable = strokes.last.map { stroke in Modifier.byCode[stroke.code] == nil && stroke.code != Key.Special.capsLock.codes.key } == true
        let repeating: [Duration] =
            (contact.key != nil && repeatable ? keyRepeat : nil).map { held in sequence(first: held.delay) { offset in offset + held.interval }.prefix { offset in offset <= hold } } ?? []
        let points = traced(path, walked: walked, adding: paced - segments.count, along: button == nil ? .linear : policy.dragCurve)
        let deltas = turns(over: paced, source: source)
        let generated = try schedule.enumerated().map { ordinal, press throws(AutomationError) -> [InputTimeline.TimedEvent] in
            let edge = ordinal == boundary ? timing.edge : nil
            switch contact {
            case .button, .hover:
                let (down, moved, up) = button?.eventTypes ?? (.mouseMoved, .mouseMoved, .mouseMoved)
                let begins = button == nil || edge.isPressed
                let start: (CGEventType, InputTimeline.Transition.Phase) = begins ? (down, .press) : (moved, .update)
                let opening = (begins ? points[...] : points.dropLast()).prefix(1).map { sample in (Duration.zero, sample, sample.at, start) }
                let moving = points.indexed().adjacentPairs().map { from, to in (step * to.index, to.element, from.element.at, (moved, InputTimeline.Transition.Phase.update)) }
                let closing = (button != nil && edge.isReleased ? points.suffix(1) : []).map { sample in (length, sample, sample.at, (up, InputTimeline.Transition.Phase.release)) }
                return try (opening + moving + closing).map { offset, sample, origin, action throws(AutomationError) -> InputTimeline.TimedEvent in
                    let (type, phase) = action
                    let event = try CGEvent.pointer(
                        type, at: sample, from: origin, button: button, clickState: press.clickState, isLifting: phase == .release, stylus: stylus, flags: flags.union(.maskNonCoalesced),
                        source: source)
                    return .init(offset: press.start + offset, event: event, transition: button.map { held in .init(phase, .button(held)) })
                }
            case .wheel(_, let unit):
                let moved = unit == .pixel && !edge.isPressed ? [] : deltas
                let tick = span / max(moved.count, 1)
                let motion = moved.indexed().map { index, share in
                    let (phase, scroll): (InputTimeline.Transition.Phase, CGScrollPhase) = index == 0 ? (.press, .began) : (.update, .changed)
                    return (tick * index, share, phase, scroll)
                }
                let ending: [(Duration, SIMD3<Int64>, InputTimeline.Transition.Phase, CGScrollPhase)] =
                    unit == .pixel && edge.isReleased ? [(moved.isEmpty ? .zero : span, .zero, .release, .ended)] : []
                let point = try AutomationError.require(path.first?.point, or: .refused)
                return try (motion + ending).map { offset, share, phase, scroll throws(AutomationError) -> InputTimeline.TimedEvent in
                    let event = try AutomationError.catching {
                        try source.scrollWheel(SIMD2(share.x, share.y), depth: share.z, unit: unit, phase: unit == .pixel ? .direct(scroll) : nil, at: point, flags: flags)
                    }
                    return .init(offset: press.start + offset, event: event, transition: unit == .pixel ? .init(phase, .wheel) : nil)
                }
            case .key, .text:
                return try strokes.indices.suffix(edge == .up ? 1 : strokes.count).map { order throws(AutomationError) -> [InputTimeline.TimedEvent] in
                    let stroke = strokes[order]
                    let isLast = order == strokes.indices.last
                    let (pressed, edge) = (press.start + spacing * order, isLast ? edge : nil)
                    let implied = stroke.impliedModifiers(holding: flags)
                    let marked = stroke.flags.union(flags).union(CGEventFlags(implied.map(\.flag)))
                    let struck = [(Duration.zero, false)] + (isLast ? repeating : []).map { offset in (offset, true) }
                    let presses = try (edge.isPressed ? struck : []).map { offset, isRepeat throws(AutomationError) in
                        try keyboard(stroke.code, .down, at: pressed + offset, flags: marked, source: source, text: stroke.text, repeating: isRepeat)
                    }
                    let lifts = try (edge.isReleased ? [max(pressed, isLast ? press.start + hold : pressed)] : []).map { offset throws(AutomationError) in
                        try keyboard(stroke.code, .up, at: offset, flags: marked, source: source)
                    }
                    return try bracket(implied, holding: flags, around: presses + lifts, edge: edge, source: source)
                }.flatMap(\.self)
            case .modifiers: return []
            }
        }.flatMap(\.self)
        let proximity: [(ActionStep.Edge, ActionStep.Sample?, Duration)] = [(.down, path.first, .zero), (.up, path.last, generated.last?.offset ?? .zero)]
        let near = try proximity.filter { edge, _, _ in usesPen && timing.edge != edge.opposite }.map { edge, sample, offset throws(AutomationError) -> InputTimeline.TimedEvent in
            let sample = try AutomationError.require(sample, or: .refused)
            return try .init(offset: offset, event: .proximity(edge, of: stylus, reporting: path, at: sample.point, flags: flags, source: source), transition: .init(edge.phase, .pen))
        }
        let (entering, leaving) = near.partitioned { event in event.transition?.phase == .release }
        let held = Modifier.allCases.filter { modifier in modifiers.contains(modifier) && !strokes.contains { $0.code == modifier.key.code } }.map(\.key)
        let events = try bracket(held, holding: [], around: entering + generated + leaving, edge: timing.edge, source: source, releasingAfter: isStationaryHover ? lastStart + hold : .zero)
        let pending = timing.edge == .down && (!modifiers.isEmpty || button != nil || contact.wheel?.unit == .pixel || !strokes.isEmpty)
        let partial = pending ? InputTimeline.Partial(contact: contact, stroke: strokes.last, modifiers: modifiers, clickState: schedule.last?.clickState ?? first) : nil
        return (events, partial)
    }

    private func traced(_ path: [ActionStep.Sample], walked: [Double], adding extra: Int, along curve: UnitCurve) -> [ActionStep.Sample] {
        let segments = path.adjacentPairs()
        let travelled = walked.last ?? 0
        let ends = walked.enumerated().map { index, distance in
            let fraction = travelled > 0 ? distance / travelled : Double(index) / Double(max(segments.count, 1))
            return index + Int((Double(max(extra, 0)) * fraction).rounded())
        }
        let interior = zip(segments, ends.adjacentPairs()).flatMap { pair, bounds in
            let steps = max(bounds.1 - bounds.0, 1)
            return (1..<steps).map { move in pair.0.mixed(with: pair.1, by: curve.value(at: Double(move) / Double(steps))) } + [pair.1]
        }
        return path.prefix(1) + interior
    }

    private func turns(over paced: Int, source: CGEventSource) -> [SIMD3<Int64>] {
        switch contact {
        case .wheel(let by, let unit) where !isPixelLift:
            let pixels = (Double(Int16.max) * source.pixelsPerLine).rounded(.down)
            let capacity = min(pixels, Double(sign: .plus, exponent: Float.significandBitCount + 1, significand: 1))
            let total = by.rounded(.toNearestOrAwayFromZero)
            let ticks = unit == .pixel ? max(paced, Int(exactly: (simd_reduce_max(abs(total)) / capacity).rounded(.up)) ?? paced) : paced
            let positions = (0...ticks).lazy.map { index in (total * Double(index) / Double(ticks)).rounded(.toNearestOrAwayFromZero) }
            return positions.adjacentPairs().map { from, to in SIMD3<Int64>(to - from) }
        case .wheel, .button, .hover, .key, .text, .modifiers: return []
        }
    }

    private func bracket(
        _ added: [(code: CGKeyCode, flag: CGEventFlags)], holding base: CGEventFlags, around inner: [InputTimeline.TimedEvent], edge: ActionStep.Edge?, source: CGEventSource,
        releasingAfter minimum: Duration = .zero
    ) throws(AutomationError) -> [InputTimeline.TimedEvent] {
        let flags = added.reductions(base) { held, modifier in held.union(modifier.flag) }
        let pressed = try zip(edge.isPressed ? added : [], flags.dropFirst()).map { modifier, held throws(AutomationError) in
            try keyboard(modifier.code, .down, at: inner.first?.offset ?? .zero, flags: held, source: source)
        }
        let released = try zip(edge.isReleased ? added.reversed() : [], flags.dropLast().reversed()).map { modifier, held throws(AutomationError) in
            try keyboard(modifier.code, .up, at: max(minimum, inner.last?.offset ?? timing.hold), flags: held, source: source)
        }
        return pressed + inner + released
    }

    private func keyboard(
        _ code: CGKeyCode, _ edge: ActionStep.Edge, at offset: Duration, flags: CGEventFlags, source: CGEventSource, text: Stroke.Text? = nil, repeating: Bool = false
    ) throws(AutomationError) -> InputTimeline.TimedEvent {
        let (event, control) = try CGEvent.key(code, edge, text: text, at: edge == .down ? path.first?.point : path.last?.point, flags: flags, source: source)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeating ? 1 : 0)
        return .init(offset: offset, event: event, transition: .init(repeating ? .update : edge.phase, control))
    }
}

@CasePathable @dynamicMemberLookup enum InputContact: Hashable, Sendable, CustomStringConvertible {
    case button(MouseButton)
    case hover
    case wheel(by: SIMD3<Double>, unit: CGScrollEventUnit)
    case key(Key)
    case text(String)
    case modifiers

    var isKeyboard: Bool {
        switch self {
        case .key, .text, .modifiers: true
        case .button, .hover, .wheel: false
        }
    }

    var landsOnControl: Bool {
        switch self {
        case .button, .wheel: true
        case .hover, .key, .text, .modifiers: false
        }
    }

    var description: String {
        switch self {
        case .button(let button): button.name.map { name in "\(name) button" } ?? "button \(button.rawValue)"
        case .hover: "hover"
        case .wheel(let by, let unit): "scroll \(by.z == 0 ? SIMD2(by.x, by.y).coordinates : by.coordinates) \(unit == .line ? "lines" : "pixels")"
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
            case .wheel: return try AutomationError.catching { try source.scrollWheel(.zero, phase: .direct(.cancelled), at: event.location, flags: event.flags) }
            case .pen:
                let release = try AutomationError.require(event.copy(), or: .refused)
                release.setIntegerValueField(.tabletProximityEventEnterProximity, value: 0)
                return release
            }
        }
    }

    struct Transition: Equatable {
        enum Phase { case press, update, release }

        let phase: Phase
        let control: Control

        init(_ phase: Phase, _ control: Control) { (self.phase, self.control) = (phase, control) }

        var pressesButton: Bool {
            switch (phase, control) {
            case (.press, .button): true
            case (.press, .key), (.press, .modifier), (.press, .wheel), (.press, .pen), (.update, _), (.release, _): false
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
            let prior = terminals[transition.control]
            let terminal: CGEvent?
            switch (transition.phase, transition.control, prior) {
            case (.press, .button, _):
                event.setIntegerValueField(.mouseEventNumber, value: Self.mouseNumber.wrappingAdd(1, ordering: .relaxed).newValue)
                terminal = try transition.control.release(from: event, source: source)
            case (.update, .button, let prior?):
                event.setIntegerValueField(.mouseEventNumber, value: prior.getIntegerValueField(.mouseEventNumber))
                terminal = try transition.control.release(from: event, source: source)
            case (.release, .button, let prior?):
                event.setIntegerValueField(.mouseEventNumber, value: prior.getIntegerValueField(.mouseEventNumber))
                terminal = nil
            case (.press, _, _): terminal = try transition.control.release(from: event, source: source)
            case (.update, _, _): terminal = prior
            case (.release, _, _): terminal = nil
            }
            try deliver(event)
            terminals[transition.control] = terminal
            terminals[.pen]?.location = event.location
        }
    }

    mutating func drain(delivering deliver: (CGEvent) throws(AutomationError) -> Void) -> [AutomationError] {
        withTaskCancellationShield { exchange(&terminals, with: [:]).values.reversed().compactMap { event in AutomationError.failure { () throws(AutomationError) in try deliver(event) } } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD where Scalar == Double { var coordinates: String { indices.map { self[$0].formatted(.roundTripping) }.joined(separator: ",") } }

extension ActionStep.Edge {
    fileprivate var opposite: Self {
        switch self {
        case .down: .up
        case .up: .down
        }
    }

    fileprivate var phase: InputTimeline.Transition.Phase {
        switch self {
        case .down: .press
        case .up: .release
        }
    }
}

extension ActionStep.Edge? {
    fileprivate var isPressed: Bool { self != .up }
    fileprivate var isReleased: Bool { self != .down }
}

extension MouseButton {
    static let names: OrderedDictionary<String, Self> = ["left": .left, "right": .right, "middle": .center]

    fileprivate var name: String? { Self.names.first { _, button in button == self }?.key }
}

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
    fileprivate static func pointer(
        _ type: CGEventType, at sample: ActionStep.Sample, from origin: SIMD2<Double>, button: MouseButton?, clickState: Int64, isLifting: Bool, stylus: ActionStep.Stylus, flags: CGEventFlags,
        source: CGEventSource
    ) throws(AutomationError) -> CGEvent {
        let mouse = try button.map { button throws(AutomationError) in try AutomationError.require(button.cgMouseButton, or: .invalidValue(.number(Double(button.rawValue)))) }
        let event = try AutomationError.require(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: sample.point, mouseButton: mouse ?? .left), or: .refused)
        let pressure = button == nil || isLifting ? 0 : sample.pressure ?? 1
        let pressed: [(CGEventField, Int64)] = button == nil ? [] : [(.mouseEventClickState, clickState)]
        let pen: (integers: [(CGEventField, Int64)], numbers: [(CGEventField, Double)]) =
            sample.usesPen ? stylus.point(sample, buttons: button.map { isLifting ? 0 : Int64(MouseButton.Mask($0).rawValue) } ?? 0, pressure: pressure) : ([], [])
        (pressed + pen.integers).forEach { field, value in event.setIntegerValueField(field, value: value) }
        pen.numbers.forEach { field, value in event.setDoubleValueField(field, value: value) }
        event.setDoubleValueField(.mouseEventPressure, value: pressure)
        event.flags = flags
        event.setPointerMovement(from: origin, to: sample.at)
        return event
    }

    fileprivate static func proximity(
        _ edge: ActionStep.Edge, of stylus: ActionStep.Stylus, reporting samples: [ActionStep.Sample], at point: CGPoint, flags: CGEventFlags, source: CGEventSource
    ) throws(AutomationError) -> CGEvent {
        let event = try AutomationError.require(CGEvent(source: source), or: .refused)
        event.type = .tabletProximity
        event.flags = flags
        event.location = point
        stylus.proximity(edge, reporting: samples).forEach { field, value in event.setIntegerValueField(field, value: value) }
        return event
    }

    fileprivate static func key(
        _ code: CGKeyCode, _ edge: ActionStep.Edge, text: Stroke.Text? = nil, at point: CGPoint?, flags: CGEventFlags, source: CGEventSource
    ) throws(AutomationError) -> (event: CGEvent, control: InputTimeline.Control) {
        let event = try AutomationError.require(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge == .down), or: .refused)
        switch (Modifier.byCode[code], code, text) {
        case (let flag?, _, _):
            event.location = point ?? event.location
            event.flags = edge == .down ? flags.union(flag) : flags.releasing(code)
            return (event, .modifier(code))
        case (nil, Key.unmappedCode, .unicode(let unicode)?):
            let units = Array(unicode.utf16)
            unsafe event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.flags = event.keyFlags(adding: flags)
            return (event, .key(code))
        case (nil, _, _):
            event.flags = event.keyFlags(adding: flags)
            return (event, .key(code))
        }
    }

    private func keyFlags(adding held: CGEventFlags) -> CGEventFlags { type == .flagsChanged ? held : held.union(flags.intersection([.maskHelp, .maskSecondaryFn, .maskNumericPad])) }
}
