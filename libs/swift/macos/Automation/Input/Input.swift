internal import Algorithms
internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Keyboard
internal import Synchronization
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

struct Input: Hashable, Sendable {
    @CasePathable @dynamicMemberLookup enum Contact: Hashable, Sendable, CustomStringConvertible {
        case button(CGMouseButton), hover, wheel(by: SIMD2<Double>, unit: CGScrollEventUnit), key(Key), text(String), modifiers

        var description: String {
            switch self {
            case .button(.left): "left button"
            case .button(.right): "right button"
            case .button(.center): "middle button"
            case .button(let button): "button \(button.rawValue + 1)"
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

    struct Schedule: Hashable, Sendable {
        let count: Int
        let every: Duration?
        let jitter: Duration
    }

    enum Control: Hashable, Sendable {
        case key(CGKeyCode)
        case modifier(CGKeyCode, UInt64)
        case button(CGMouseButton, up: CGEventType)
        case wheel
        case pen

        var modifier: CGEventFlags {
            switch self {
            case .modifier(_, let flag): CGEventFlags(rawValue: flag)
            case .key, .button, .wheel, .pen: []
            }
        }

        func release(from event: CGEvent, source: CGEventSource, flags: CGEventFlags) -> CGEvent? {
            let point = SIMD2(Double(event.location.x), Double(event.location.y))
            switch self {
            case .key(let code): return CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.stamped(flags: flags, at: point)
            case .modifier(let code, _): return CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.stamped(flags: flags, at: point, as: .flagsChanged)
            case .button(_, let up):
                return event.copy()?.stamped(
                    flags: flags, at: point, as: up, integers: [(.mouseEventDeltaX, 0), (.mouseEventDeltaY, 0), (.tabletEventPointButtons, 0)],
                    doubles: [(.mouseEventPressure, 0), (.tabletEventPointPressure, 0)])
            case .wheel:
                return CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)?.stamped(
                    flags: flags, at: point, integers: [(.scrollWheelEventScrollPhase, Int64(CGScrollPhase.cancelled.rawValue))])
            case .pen: return event.copy()?.stamped(flags: flags, at: point, integers: [(.tabletProximityEventEnterProximity, 0)])
            }
        }
    }

    enum Transition {
        case press(Control)
        case update(Control)
        case release(Control)
    }

    struct TimedEvent {
        let offset: Duration
        let event: CGEvent
        let transition: Transition?
    }

    final class Source: Sendable {
        private let native: Mutex<CGEventSource>
        let stateID: Int64
        let keyboardType: CGEventSourceKeyboardType

        init?() {
            switch CGEventSource(stateID: .privateState) {
            case let source?:
                stateID = Int64(source.sourceStateID.rawValue)
                keyboardType = source.keyboardType
                native = Mutex(source)
            case nil: return nil
            }
        }

        func withSource<Value, Failure: Error>(_ use: (CGEventSource) throws(Failure) -> Value) throws(Failure) -> Value { try native.withLock { source throws(Failure) in try use(source) } }
    }

    let contact: Contact
    let path: [ActionStep.Sample]
    let hold: Duration
    let modifiers: Set<Modifier>
    let schedule: Schedule
    let edges: Set<ActionStep.Edge>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD2 where Scalar == Double {
    var coordinates: String {
        let format = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))
        return "\(x.formatted(format)),\(y.formatted(format))"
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

extension Input {
    static let replyLimit: Duration = .seconds(120)
    private static let modifierFlags: [CGKeyCode: CGEventFlags] = Dictionary(
        uniqueKeysWithValues: Modifier.allCases.flatMap { modifier in [(modifier.key.code, modifier.key.flag)] + (modifier.rightKey.map { right in [(right.code, right.flag)] } ?? []) })
    private static let tablet: Int64 = 1
    private static let tabletPoint: [(CGEventField, Int64)] = [(.mouseEventSubtype, Int64(CGEventMouseSubtype.tabletPoint.rawValue))]
    private static let penProximity: [(CGEventField, Int64)] = [
        (.tabletProximityEventPointerType, Int64(NX_TABLET_POINTER_PEN)), (.tabletProximityEventDeviceID, tablet),
        (
            .tabletProximityEventCapabilityMask,
            Int64(NX_TABLET_CAPABILITY_ABSXMASK | NX_TABLET_CAPABILITY_ABSYMASK | NX_TABLET_CAPABILITY_PRESSUREMASK | NX_TABLET_CAPABILITY_TILTXMASK | NX_TABLET_CAPABILITY_TILTYMASK)
        )
    ]

    func timeline(
        doubleClick interval: Duration, keyRepeat: (delay: Duration, interval: Duration)?, frame: (SIMD2<Double>?) throws(DomainError<AutomationReason>) -> Duration,
        layout: (Character, Set<Modifier>) -> [Stroke]?, clickState first: Int64, source: CGEventSource? = nil, using generator: inout some RandomNumberGenerator
    ) throws(DomainError<AutomationReason>) -> [TimedEvent] {
        let walked: [Double] = path.adjacentPairs().map { from, to in simd_distance(from.at, to.at) }.reductions(+)
        let (travelled, traced, pacing) = (walked.last ?? 0, walked.isEmpty ? [] : path.map(\.at), min(interval / 4, .milliseconds(80)))
        let (travel, framed, least, cadence, strokes, spacing): (Double, [SIMD2<Double>?], Int, Duration, [Stroke], Duration) =
            switch contact {
            case .button: (travelled, traced, max(walked.count, hold == .zero && travelled > 0 ? min(max(Int((travelled / 24).rounded(.up)), 3), 12) : 0), pacing, [], .zero)
            case .hover: (travelled, traced, walked.count, pacing, [], .zero)
            case .wheel(let by, _): (max(by.x.magnitude, by.y.magnitude), path.isEmpty ? [nil] : path.map(\.at), 1, pacing, [], .zero)
            case .key(let key): (0, [], 0, keyRepeat?.interval ?? .zero, try DomainError<AutomationReason>.catching { try KeyChord(key, modifiers).strokes(on: layout) }, .zero)
            case .text(let text): (0, [], 0, keyRepeat?.interval ?? .zero, Stroke.typing(text), .milliseconds(1))
            case .modifiers: (0, [], 0, pacing, [], .zero)
            }
        let refresh = try framed.map(frame).max() ?? .zero
        let reach = Int(exactly: (refresh > .zero ? min(hold / refresh, travel.rounded()) : 0).rounded(.down)) ?? 0
        let paced = max(least, reach)
        let span = max(hold, refresh * paced)
        let button = contact.button
        let length = span + (button == nil ? .zero : refresh)
        let step = span / max(paced, 1)
        let every = schedule.every ?? max(length, cadence)
        let deltas: [Duration] = (1..<schedule.count).map { _ in max(every + schedule.jitter * Double.random(in: -1...1, using: &generator), length) }
        let starts: [Duration] = deltas.reductions(Duration.zero, +)
        let clickStates: [Int64] = deltas.reductions(first) { (state: Int64, delta: Duration) -> Int64 in delta < interval ? state + 1 : 1 }
        let presses: [(start: Duration, clickState: Int64, edges: Set<ActionStep.Edge>)] =
            switch (starts.last ?? .zero) + max(length, spacing * (strokes.count - 1)) {
            case ...Self.replyLimit:
                starts.indices.map { (index: Int) -> (start: Duration, clickState: Int64, edges: Set<ActionStep.Edge>) in
                    let entered: Set<ActionStep.Edge> = index > 0 ? [.down] : []
                    let leaving: Set<ActionStep.Edge> = index < starts.count - 1 ? [.up] : []
                    return (starts[index], clickStates[index], edges.union(entered).union(leaving))
                }
            case _: throw .init(subject: "\(schedule.count)x \(contact)", reason: .pastReplyDeadline(Self.replyLimit))
            }
        let flags = CGEventFlags(modifiers.map(\.key.flag))
        let stylus: ActionStep.Sample? = path.prefix(1).first { sample in sample.pressure != nil || sample.tilt != nil }
        let repeatable = strokes.last.map { stroke in Self.modifierFlags[stroke.code] == nil && stroke.code != Key.Special.capsLock.codes.key } == true
        let repeating: [Duration] =
            (contact.key != nil && repeatable ? keyRepeat : nil).map { held in sequence(first: held.delay) { offset in offset + held.interval }.prefix { offset in offset <= hold } } ?? []
        let (down, moved, up): (CGEventType, CGEventType, CGEventType?) =
            switch button {
            case nil: (.mouseMoved, .mouseMoved, nil)
            case .left: (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
            case .right: (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
            case .some: (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
            }
        let ends: [Int] = walked.indexed().map { index, distance in
            index + 1 + Int((Double(paced - walked.count) * (travel > 0 ? distance / travel : Double(index + 1) / Double(walked.count))).rounded())
        }
        let points: [ActionStep.Sample] =
            Array(path.prefix(1))
            + zip(path.adjacentPairs(), ([0] + ends).adjacentPairs()).flatMap { pair, bounds -> [ActionStep.Sample] in
                stride(from: 1, through: bounds.1 - bounds.0, by: 1).map { move -> ActionStep.Sample in
                    let linear = Double(move) / Double(bounds.1 - bounds.0)
                    let share = button == nil ? linear : linear * linear * (3 - 2 * linear)
                    return ActionStep.Sample(
                        at: pair.0.at + (pair.1.at - pair.0.at) * share, pressure: pair.0.pressure.map { start in start + ((pair.1.pressure ?? start) - start) * share },
                        tilt: pair.0.tilt.map { start in start + ((pair.1.tilt ?? start) - start) * share })
                }
            }
        let generated: [(offset: Duration, event: CGEvent?)] =
            switch contact {
            case .button, .hover:
                presses.flatMap { press -> [(offset: Duration, event: CGEvent?)] in
                    let opening: CGEventType = press.edges.contains(.down) ? down : moved
                    let lifted: [(offset: Duration, type: CGEventType, point: Int)] = up.map { up in press.edges.contains(.up) ? [(press.start + length, up, points.count - 1)] : [] } ?? []
                    let moments: [(offset: Duration, type: CGEventType, point: Int)] =
                        (lifted.isEmpty || press.edges.contains(.down) || points.count > 1 ? [(press.start, opening, 0)] : [])
                        + points.indices.dropFirst().map { point in (press.start + step * point, moved, point) } + lifted
                    return moments.map { offset, type, point in
                        let sample = points[point]
                        let lifting = type == up
                        let delta: SIMD2<Double> = lifting || point == 0 ? .zero : sample.at.rounded(.toNearestOrAwayFromZero) - points[point - 1].at.rounded(.toNearestOrAwayFromZero)
                        let (pressure, touching): (Double, Int64) = lifting ? (0, 0) : (sample.pressure ?? 1, 1)
                        let moving: [(CGEventField, Int64)] = [(.mouseEventDeltaX, Int64(delta.x)), (.mouseEventDeltaY, Int64(delta.y))]
                        let (integers, doubles): ([(CGEventField, Int64)], [(CGEventField, Double)]) =
                            switch (button, stylus) {
                            case (nil, nil): (moving, [])
                            case (nil, .some): (Self.tabletPoint + moving, [])
                            case (.some, nil): (moving + [(.mouseEventClickState, press.clickState)], [(.mouseEventPressure, pressure)])
                            case (.some, .some):
                                (
                                    Self.tabletPoint + moving + [(.mouseEventClickState, press.clickState), (.tabletEventDeviceID, Self.tablet), (.tabletEventPointButtons, touching)],
                                    [(.mouseEventPressure, pressure), (.tabletEventPointPressure, pressure), (.tabletEventTiltX, sample.tilt?.x ?? 0), (.tabletEventTiltY, sample.tilt?.y ?? 0)]
                                )
                            }
                        return (
                            offset,
                            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: .zero, mouseButton: button ?? .left)?.stamped(
                                flags: flags.union(.maskNonCoalesced), at: sample.at, integers: integers, doubles: doubles)
                        )
                    }
                }
            case .wheel(let by, let unit):
                presses.flatMap { press -> [(offset: Duration, share: SIMD2<Double>, phase: CGScrollPhase)] in
                    let shares: [SIMD2<Double>] = (0...paced).map { index in (by * Double(index) / Double(paced)).rounded(.toNearestOrAwayFromZero) }.adjacentPairs().map { from, to in to - from }
                    let ended: [(offset: Duration, share: SIMD2<Double>, phase: CGScrollPhase)] = unit == .pixel && press.edges.contains(.up) ? [(press.start + span, .zero, .ended)] : []
                    return shares.indexed().map { index, share in (press.start + step * index, share, index == 0 && press.edges.contains(.down) ? .began : .changed) } + ended
                }.map { offset, share, phase in
                    let phased: [(CGEventField, Int64)] = unit == .pixel ? [(.scrollWheelEventScrollPhase, Int64(phase.rawValue))] : []
                    return (
                        offset,
                        CGEvent(scrollWheelEvent2Source: source, units: unit, wheelCount: 2, wheel1: Int32(share.y), wheel2: Int32(share.x), wheel3: 0)?.stamped(
                            flags: flags, at: path.first?.at, integers: phased)
                    )
                }
            case .key, .text:
                presses.flatMap { press in
                    strokes.indexed().flatMap { order, stroke -> [(offset: Duration, event: CGEvent?)] in
                        let pressed = press.start + spacing * order
                        let tapped: Set<ActionStep.Edge> = press.edges.contains(.down) ? Set(ActionStep.Edge.allCases) : []
                        let (posted, lifted, repeats): (Set<ActionStep.Edge>, Duration, [Duration]) =
                            order == strokes.indices.last ? (press.edges, max(pressed, press.start + hold), repeating) : (tapped, pressed, [])
                        let typed: [(offset: Duration, event: CGEvent?)] = ActionStep.Edge.allCases.filter(posted.contains).flatMap { edge -> [(offset: Duration, event: CGEvent?)] in
                            switch edge {
                            case .down:
                                [(pressed, keyboard(stroke.code, .down, flags: stroke.flags.union(flags), source: source, text: stroke.text))]
                                    + repeats.map { offset in (pressed + offset, keyboard(stroke.code, .down, flags: stroke.flags.union(flags), source: source, text: stroke.text, repeating: true)) }
                            case .up: [(lifted, keyboard(stroke.code, .up, flags: stroke.flags.union(flags), source: source))]
                            }
                        }
                        return bracket(
                            Modifier.allCases.filter { modifier in stroke.flags.contains(modifier.key.flag) && !modifiers.contains(modifier) }, holding: flags, around: typed, edges: posted,
                            source: source)
                    }
                }
            case .modifiers: []
            }
        let proximal: Set<ActionStep.Edge> = stylus.map { _ in edges } ?? []
        let proximity = { (edge: ActionStep.Edge, entering: Int64, at: SIMD2<Double>?, offset: Duration) -> [(offset: Duration, event: CGEvent?)] in
            [edge].filter(proximal.contains).map { _ in
                (offset, CGEvent(source: source)?.stamped(flags: flags, at: at, as: .tabletProximity, integers: [(.tabletProximityEventEnterProximity, entering)] + Self.penProximity))
            }
        }
        return try bracket(
            Modifier.allCases.filter(modifiers.contains), holding: [],
            around: proximity(.down, 1, path.first?.at, .zero) + generated + proximity(.up, 0, path.last?.at, generated.last?.offset ?? .zero), edges: edges, source: source
        ).map { offset, event throws(DomainError<AutomationReason>) -> TimedEvent in
            switch event {
            case let event?: TimedEvent(offset: offset, event: event, transition: transition(of: event, button: button, up: up))
            case nil: throw .init(subject: "\(contact)", reason: .refused)
            }
        }
    }

    private func transition(of event: CGEvent, button: CGMouseButton?, up: CGEventType?) -> Transition? {
        switch event.type {
        case .keyDown, .keyUp:
            let key = Control.key(CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))
            return switch (event.type, event.getIntegerValueField(.keyboardEventAutorepeat)) {
            case (.keyDown, 0): .press(key)
            case (.keyDown, _): .update(key)
            default: .release(key)
            }
        case .flagsChanged:
            let code = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            return Self.modifierFlags[code].map { flag in
                let control = Control.modifier(code, flag.rawValue)
                return event.flags.contains(flag) ? .press(control) : .release(control)
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return button.flatMap { button in
                up.map { up in
                    let control = Control.button(button, up: up)
                    return switch event.type {
                    case .leftMouseDown, .rightMouseDown, .otherMouseDown: .press(control)
                    case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: .update(control)
                    default: .release(control)
                    }
                }
            }
        case .scrollWheel:
            return switch CGScrollPhase(rawValue: UInt32(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventScrollPhase))) {
            case .began: .press(.wheel)
            case .changed: .update(.wheel)
            case .ended, .cancelled: .release(.wheel)
            default: nil
            }
        case .tabletProximity: return event.getIntegerValueField(.tabletProximityEventEnterProximity) == 0 ? .release(.pen) : .press(.pen)
        default: return nil
        }
    }

    private func bracket(
        _ added: [Modifier], holding base: CGEventFlags, around inner: [(offset: Duration, event: CGEvent?)], edges: Set<ActionStep.Edge>, source: CGEventSource?
    ) -> [(offset: Duration, event: CGEvent?)] {
        let pressed: [(offset: Duration, event: CGEvent?)] =
            edges.contains(.down)
            ? zip(added, added.reductions(base) { held, modifier in held.union(modifier.key.flag) }.dropFirst()).map { modifier, held in
                (inner.first?.offset ?? .zero, keyboard(modifier.key.code, .down, flags: held, source: source))
            } : []
        let released: [(offset: Duration, event: CGEvent?)] =
            edges.contains(.up)
            ? zip(added.reversed(), added.reversed().reductions(base.union(CGEventFlags(added.map(\.key.flag)))) { held, modifier in held.subtracting(modifier.key.flag) }.dropFirst()).map {
                modifier, held in (inner.last?.offset ?? hold, keyboard(modifier.key.code, .up, flags: held, source: source))
            } : []
        return pressed + inner + released
    }

    private func keyboard(_ code: CGKeyCode, _ edge: ActionStep.Edge, flags: CGEventFlags, source: CGEventSource?, text: Stroke.Text? = nil, repeating: Bool = false) -> CGEvent? {
        CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge == .down).map { made in
            let active = Self.modifierFlags[code].map { flag in edge == .down ? flags.union(flag) : flags.subtracting(flag) } ?? flags
            let event = made.stamped(
                flags: ([CGEventType.keyDown, .keyUp].contains(made.type) ? made.flags.intersection([.maskHelp, .maskSecondaryFn, .maskNumericPad]) : []).union(active), at: path.first?.at,
                integers: repeating ? [(.keyboardEventAutorepeat, 1)] : [])
            switch (code, text) {
            case (Key.unmappedCode, .unicode(let unicode)):
                let units = Array(unicode.utf16)
                unsafe event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            default: break
            }
            return event
        }
    }
}
