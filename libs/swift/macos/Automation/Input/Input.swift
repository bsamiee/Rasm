internal import Algorithms
internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import KeyLayout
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

    enum Edge: String, CaseIterable, Decodable, Hashable, Sendable { case down, up }

    struct Sample: Hashable, Sendable, CustomStringConvertible {
        let at: SIMD2<Double>
        let pressure: Double?
        let tilt: SIMD2<Double>?

        var description: String { at.coordinates }
    }

    struct Schedule: Hashable, Sendable {
        let count: Int
        let every: Duration?
        let jitter: Duration
    }

    let contact: Contact
    let path: [Sample]
    let hold: Duration
    let modifiers: Set<Modifier>
    let schedule: Schedule
    let edges: Set<Edge>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD2 where Scalar == Double {
    var coordinates: String {
        let format = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17))
        return "\(x.formatted(format)),\(y.formatted(format))"
    }
}

extension Input {
    static let replyLimit: Duration = .seconds(120)
    private static let tablet: Int64 = 1
    private static let stylus: [(CGEventField, Int64)] = [
        (.tabletProximityEventPointerType, Int64(NX_TABLET_POINTER_PEN)), (.tabletProximityEventDeviceID, tablet),
        (
            .tabletProximityEventCapabilityMask,
            Int64(NX_TABLET_CAPABILITY_ABSXMASK | NX_TABLET_CAPABILITY_ABSYMASK | NX_TABLET_CAPABILITY_PRESSUREMASK | NX_TABLET_CAPABILITY_TILTXMASK | NX_TABLET_CAPABILITY_TILTYMASK)
        )
    ]

    func timeline(
        doubleClick interval: Duration, keyRepeat: (delay: Duration, interval: Duration)?, frame: (SIMD2<Double>?) throws(DomainError<AutomationReason>) -> Duration,
        layout: (Character, Set<Modifier>) -> [Stroke]?, clickState first: Int64, using generator: inout some RandomNumberGenerator
    ) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let walked: [Double] = path.adjacentPairs().map { from, to in simd_distance(from.at, to.at) }.reductions(+)
        let (travelled, traced, pacing) = (walked.last ?? 0, walked.isEmpty ? [] : path.map(\.at), min(interval / 4, .milliseconds(80)))
        let (travel, drag, framed, least, cadence): (Double, Bool, [SIMD2<Double>?], Int, Duration) =
            switch contact {
            case .button: (travelled, !walked.isEmpty, traced, max(walked.count, hold == .zero && travelled > 0 ? min(12, max(3, Int((travelled / 24).rounded(.up)))) : 0), pacing)
            case .hover: (travelled, false, traced, walked.count, pacing)
            case .wheel(let by, _): (max(by.x.magnitude, by.y.magnitude), false, path.isEmpty ? [nil] : path.map(\.at), 1, pacing)
            case .key, .text: (0, false, [], 0, keyRepeat?.interval ?? .zero)
            case .modifiers: (0, false, [], 0, pacing)
            }
        let refresh = try framed.map(frame).max() ?? .zero
        let reach = Int(exactly: (refresh > .zero ? min(hold / refresh, travel.rounded()) : 0).rounded(.down)) ?? 0
        let paced = framed.isEmpty ? 0 : max(least, reach)
        let span = max(hold, refresh * paced)
        let length = span + (drag ? refresh : .zero)
        let step = span / max(paced, 1)
        let every = schedule.every ?? max(length, cadence)
        let deltas: [Duration] = (1..<schedule.count).map { _ in max(every + schedule.jitter * Double.random(in: -1...1, using: &generator), length) }
        let starts: [Duration] = deltas.reductions(Duration.zero, +)
        let clickStates: [Int64] = deltas.reductions(first) { (state: Int64, delta: Duration) -> Int64 in delta < interval ? state + 1 : 1 }
        let presses: [(start: Duration, clickState: Int64, edges: Set<Edge>)] = zip(starts, clickStates).enumerated().map {
            (index: Int, press: (Duration, Int64)) -> (start: Duration, clickState: Int64, edges: Set<Edge>) in
            let entered: Set<Edge> = index > 0 ? [.down] : []
            let leaving: Set<Edge> = index < schedule.count - 1 ? [.up] : []
            return (start: press.0, clickState: press.1, edges: edges.union(entered).union(leaving))
        }
        let strokes: [Stroke] =
            try contact.key.map { key throws(DomainError<AutomationReason>) in try DomainError<AutomationReason>.catching { try key.strokes(holding: modifiers, on: layout) } } ?? []
        let flags = CGEventFlags(modifiers.map(\.key.flag))
        let pen = path.first.map { sample in sample.pressure != nil || sample.tilt != nil } ?? false

        func pointing(_ button: CGMouseButton?) -> [(offset: Duration, event: CGEvent?)] {
            let ends: [Int] = walked.indexed().map { index, distance in
                index + 1 + Int((Double(paced - walked.count) * (travel > 0 ? distance / travel : Double(index + 1) / Double(walked.count))).rounded())
            }
            let points: [Sample] =
                Array(path.prefix(1))
                + zip(path.adjacentPairs(), ([0] + ends).adjacentPairs()).flatMap { pair, bounds -> [Sample] in
                    (1...(bounds.1 - bounds.0)).map { move -> Sample in
                        let linear = Double(move) / Double(bounds.1 - bounds.0)
                        let share = drag && bounds.1 - bounds.0 > 1 ? linear * linear * (3 - 2 * linear) : linear
                        return Sample(
                            at: pair.0.at + (pair.1.at - pair.0.at) * share, pressure: pair.0.pressure.map { start in start + ((pair.1.pressure ?? start) - start) * share },
                            tilt: pair.0.tilt.map { start in start + ((pair.1.tilt ?? start) - start) * share })
                    }
                }
            let (down, moved, up): (CGEventType, CGEventType, CGEventType?) =
                switch button {
                case nil: (.mouseMoved, .mouseMoved, nil)
                case .left: (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
                case .right: (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
                case .some: (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
                }
            let mouse = { (type: CGEventType) in CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button ?? .left) }
            return presses.flatMap { press -> [(offset: Duration, event: CGEvent?)] in
                let lifted: [(offset: Duration, type: CGEventType, point: Int)] = press.edges.contains(.up) ? up.map { kind in [(press.start + length, kind, points.count - 1)] } ?? [] : []
                let moments: [(offset: Duration, type: CGEventType, point: Int)] =
                    (lifted.isEmpty || press.edges.contains(.down) || points.count > 1 ? [(press.start, press.edges.contains(.down) ? down : moved, 0)] : [])
                    + points.indices.dropFirst().map { point in (press.start + step * point, moved, point) } + lifted
                return moments.map { offset, type, point in
                    let sample = points[point]
                    let lifting = type == up
                    let delta: SIMD2<Double> = lifting || point == 0 ? .zero : sample.at.rounded(.toNearestOrAwayFromZero) - points[point - 1].at.rounded(.toNearestOrAwayFromZero)
                    let pressure: Double = lifting ? 0 : sample.pressure ?? 1
                    let integers: [(CGEventField, Int64)] =
                        (pen ? [(.mouseEventSubtype, Int64(CGEventMouseSubtype.tabletPoint.rawValue))] : []) + [(.mouseEventDeltaX, Int64(delta.x)), (.mouseEventDeltaY, Int64(delta.y))]
                        + (button == nil ? [] : [(.mouseEventClickState, press.clickState)] + (pen ? [(.tabletEventDeviceID, Self.tablet), (.tabletEventPointButtons, lifting ? 0 : 1)] : []))
                    let doubles: [(CGEventField, Double)] =
                        button == nil
                        ? []
                        : [(.mouseEventPressure, pressure)] + (pen ? [(.tabletEventPointPressure, pressure), (.tabletEventTiltX, sample.tilt?.x ?? 0), (.tabletEventTiltY, sample.tilt?.y ?? 0)] : [])
                    return (offset, event(mouse(type), flags: flags.union(.maskNonCoalesced), at: sample.at, integers: integers, doubles: doubles))
                }
            }
        }

        func scrolling(_ by: SIMD2<Double>, _ unit: CGScrollEventUnit) -> [(offset: Duration, event: CGEvent?)] {
            let shares: [SIMD2<Double>] = (0...paced).map { index in (by * Double(index) / Double(paced)).rounded(.toNearestOrAwayFromZero) }.adjacentPairs().map { from, to in to - from }
            let wheel = { (share: SIMD2<Double>, phase: CGScrollPhase) in
                event(
                    CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 2, wheel1: Int32(share.y), wheel2: Int32(share.x), wheel3: 0), flags: flags, at: path.first?.at,
                    integers: unit == .pixel ? [(.scrollWheelEventScrollPhase, Int64(phase.rawValue))] : [])
            }
            return presses.flatMap { press -> [(offset: Duration, event: CGEvent?)] in
                shares.indexed().map { index, share in (press.start + step * index, wheel(share, index == 0 && press.edges.contains(.down) ? .began : .changed)) }
                    + (unit == .pixel && press.edges.contains(.up) ? [(press.start + span, wheel(.zero, .ended))] : [])
            }
        }

        func pressing() -> [(offset: Duration, event: CGEvent?)] {
            let repeats: [Duration] = keyRepeat.map { repeating in Array(sequence(first: repeating.delay) { offset in offset + repeating.interval }.prefix { offset in offset <= hold }) } ?? []
            return presses.flatMap { press in
                strokes.indexed().flatMap { order, stroke -> [(offset: Duration, event: CGEvent?)] in
                    let last = order == strokes.indices.last
                    let posted: Set<Edge> = last ? press.edges : press.edges.contains(.down) ? Set(Edge.allCases) : []
                    let downs: [Duration] = posted.contains(.down) ? [press.start] + (last ? repeats.map { offset in press.start + offset } : []) : []
                    let ups: [Duration] = posted.contains(.up) ? [press.start + (last ? hold : .zero)] : []
                    return bracket(
                        Modifier.allCases.filter { modifier in stroke.flags.contains(modifier.key.flag) && !modifiers.contains(modifier) }, holding: flags,
                        around: downs.map { offset in (offset, keyboard(stroke.code, .down, flags: stroke.flags, text: stroke.text)) }
                            + ups.map { offset in (offset, keyboard(stroke.code, .up, flags: stroke.flags)) }, edges: posted)
                }
            }
        }

        func typing(_ text: String) -> [(offset: Duration, event: CGEvent?)] {
            let typed = Stroke.typing(text)
            return presses.flatMap { press in
                typed.indexed().flatMap { index, stroke -> [(offset: Duration, event: CGEvent?)] in
                    let pressed = press.start + .milliseconds(1) * index
                    return (press.edges.contains(.down) ? [(pressed, keyboard(stroke.code, .down, flags: flags, text: stroke.text))] : [])
                        + (press.edges.contains(.up) ? [(index == typed.indices.last ? max(pressed, press.start + hold) : pressed, keyboard(stroke.code, .up, flags: flags))] : [])
                }
            }
        }

        let generated: [(offset: Duration, event: CGEvent?)] =
            switch contact {
            case .button(let button): pointing(button)
            case .hover: pointing(nil)
            case .wheel(let by, let unit): scrolling(by, unit)
            case .key: pressing()
            case .text(let text): typing(text)
            case .modifiers: []
            }
        let course: [(offset: Duration, event: CGEvent?)] =
            switch max(deltas.reduce(Duration.zero, +) + length, generated.map(\.offset).max() ?? .zero) {
            case ...Self.replyLimit: generated
            case _: throw .init(subject: "\(schedule.count)x \(contact)", reason: .pastReplyDeadline(Self.replyLimit))
            }
        let proximity = { (edge: Edge, sample: Sample?, offset: Duration) -> [(offset: Duration, event: CGEvent?)] in
            [edge].filter { posted in pen && edges.contains(posted) }.map { posted in
                (offset, event(CGEvent(source: nil), flags: flags, at: sample?.at, type: .tabletProximity, integers: [(.tabletProximityEventEnterProximity, posted == .down ? 1 : 0)] + Self.stylus))
            }
        }
        return try bracket(
            Modifier.allCases.filter(modifiers.contains), holding: [], around: proximity(.down, path.first, .zero) + course + proximity(.up, path.last, course.last?.offset ?? .zero), edges: edges
        ).map { offset, event throws(DomainError<AutomationReason>) -> (offset: Duration, event: CGEvent) in
            switch event {
            case let event?: (offset, event)
            case nil: throw .init(subject: "\(contact)", reason: .refused)
            }
        }
    }

    private func bracket(_ added: [Modifier], holding base: CGEventFlags, around inner: [(offset: Duration, event: CGEvent?)], edges: Set<Edge>) -> [(offset: Duration, event: CGEvent?)] {
        let pressed: [(offset: Duration, event: CGEvent?)] =
            edges.contains(.down)
            ? zip(added, added.reductions(base) { held, modifier in held.union(modifier.key.flag) }.dropFirst()).map { modifier, held in
                (inner.first?.offset ?? .zero, keyboard(modifier.key.code, .down, flags: held))
            } : []
        let released: [(offset: Duration, event: CGEvent?)] =
            edges.contains(.up)
            ? zip(added.reversed(), added.reversed().reductions(base.union(CGEventFlags(added.map(\.key.flag)))) { held, modifier in held.subtracting(modifier.key.flag) }.dropFirst()).map {
                modifier, held in (inner.last?.offset ?? hold, keyboard(modifier.key.code, .up, flags: held))
            } : []
        return pressed + inner + released
    }

    private func keyboard(_ code: CGKeyCode, _ edge: Edge, flags: CGEventFlags, text: Stroke.Text? = nil) -> CGEvent? {
        event(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: edge == .down), flags: flags, at: path.first?.at, text: text)
    }

    private func event(
        _ made: CGEvent?, flags: CGEventFlags, at point: SIMD2<Double>? = nil, text: Stroke.Text? = nil, type: CGEventType? = nil, integers: [(CGEventField, Int64)] = [],
        doubles: [(CGEventField, Double)] = []
    ) -> CGEvent? {
        made.map { event in
            event.flags = (event.type == .keyDown || event.type == .keyUp ? event.flags.intersection([.maskHelp, .maskSecondaryFn, .maskNumericPad]) : []).union(flags)
            _ = point.map { at in event.location = CGPoint(x: at.x, y: at.y) }
            _ = type.map { kind in event.type = kind }
            integers.forEach { field, value in event.setIntegerValueField(field, value: value) }
            doubles.forEach { field, value in event.setDoubleValueField(field, value: value) }
            _ = text.map { text in
                let typed: String =
                    switch text {
                    case .deadKey: ""
                    case .unicode(let unicode): unicode
                    }
                typed.withCString(encodedAs: UTF16.self) { units in unsafe event.keyboardSetUnicodeString(stringLength: typed.utf16.count, unicodeString: units) }
            }
            return event
        }
    }
}
