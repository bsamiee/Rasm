internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import KeyLayout

// --- [MODELS] --------------------------------------------------------------------------

struct Input: Hashable, Sendable {
    @CasePathable
    enum Contact: Hashable, Sendable, CustomStringConvertible {
        case button(CGMouseButton)
        case hover
        case wheel(by: SIMD2<Double>, unit: CGScrollEventUnit)
        case key(Key)
        case text(String)
        case modifiers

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

    enum Edge: String, CaseIterable, Decodable, Hashable, Sendable {
        case down
        case up
    }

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
    private struct Timing {
        let presses: [(start: Duration, clickState: Int64, edges: Set<Edge>)]
        let span: Duration
        let dragSettle: Duration
        let step: Duration
        let paced: Int
        let walked: [Double]
        let travel: Double
        let isDrag: Bool
    }

    static let replyLimit: Duration = .seconds(120)
    private static let tabletDeviceID: Int64 = 1

    func timeline(
        doubleClick interval: Duration,
        keyRepeat: (delay: Duration, interval: Duration)?,
        frame: (SIMD2<Double>?) throws(DomainError<AutomationReason>) -> Duration,
        layout: (Character, Set<Modifier>) -> [Stroke]?,
        clickState first: Int64,
        using generator: inout some RandomNumberGenerator,
    ) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let timing = try computeTiming(doubleClick: interval, keyRepeat: keyRepeat, frame: frame, clickState: first, using: &generator)
        let held = CGEventFlags(modifiers.map(\.key.flag))
        let pen: Bool = path.first.map { sample in sample.pressure != nil || sample.tilt != nil } ?? false
        let course: [(offset: Duration, event: CGEvent)] =
            switch contact {
                case .button(let button):
                    try pointerTimeline(button: button, timing: timing, pen: pen, held: held)
                case .hover:
                    try pointerTimeline(button: nil, timing: timing, pen: pen, held: held)
                case .wheel(let by, let unit):
                    try wheelTimeline(by: by, unit: unit, timing: timing, held: held)
                case .key(let key):
                    try keyTimeline(key: key, presses: timing.presses, keyRepeat: keyRepeat, layout: layout, held: held)
                case .text(let text):
                    try textTimeline(text: text, presses: timing.presses, held: held)
                case .modifiers:
                    []
            }
        guard course.allSatisfy({ sample in sample.offset <= Self.replyLimit }) else {
            throw DomainError<AutomationReason>(subject: "\(schedule.count)x \(contact)", reason: .pastReplyDeadline(Self.replyLimit))
        }
        let (enter, leave) = try proximityEvents(pen: pen, held: held, endOffset: course.last?.offset ?? .zero)
        return try bracket(Modifier.allCases.filter(modifiers.contains), holding: [], around: enter + course + leave, edges: edges)
    }

    // --- [TIMING]

    private func computeTiming(
        doubleClick interval: Duration,
        keyRepeat: (delay: Duration, interval: Duration)?,
        frame: (SIMD2<Double>?) throws(DomainError<AutomationReason>) -> Duration,
        clickState first: Int64,
        using generator: inout some RandomNumberGenerator,
    ) throws(DomainError<AutomationReason>) -> Timing {
        let distances: [Double] =
            if contact.is(\.button) || contact.is(\.hover) {
                zip(path, path.dropFirst()).map { first, second in
                    let step: SIMD2<Double> = second.at - first.at
                    return (step * step).sum().squareRoot()
                }
            } else {
                []
            }
        let walked: [Double] = Array(
            sequence(state: (remaining: distances.makeIterator(), total: 0.0)) { state -> Double? in
                guard let distance = state.remaining.next() else { return nil }
                state.total += distance
                return state.total
            }
        )
        let (travel, isDrag, moving): (Double, Bool, Bool) =
            switch contact {
                case .button, .hover:
                    (walked.last ?? 0, contact.is(\.button) && !walked.isEmpty, !walked.isEmpty)
                case .wheel(let by, _):
                    (max(by.x.magnitude, by.y.magnitude), false, true)
                case .key, .text, .modifiers:
                    (0, false, false)
            }
        let refresh: Duration =
            if moving {
                try (path.isEmpty ? [Optional<SIMD2<Double>>.none] : path.map(\.at))
                    .map(frame)
                    .max() ?? .zero
            } else {
                .zero
            }
        let dragMinimum: Int = isDrag && hold == .zero && travel > 0 ? min(12, max(3, Int((travel / 24).rounded(.up)))) : 0
        let rawHeldSteps: Double = refresh > .zero ? min(hold / refresh, travel.rounded()) : 0
        let heldSteps: Int = rawHeldSteps.isFinite && rawHeldSteps > 0 ? Int(min(rawHeldSteps, Double(Int.max))) : 0
        let paced: Int = moving ? max(contact.is(\.wheel) ? 1 : max(walked.count, dragMinimum), heldSteps) : 0
        let span: Duration = max(hold, refresh * paced)
        let dragSettle: Duration = isDrag ? refresh : .zero
        let pressDuration: Duration = span + dragSettle
        let step: Duration = span / max(paced, 1)
        let every: Duration =
            schedule.every
            ?? (contact.is(\.key) || contact.is(\.text)
                ? max(pressDuration, keyRepeat?.interval ?? .zero)
                : max(pressDuration, min(interval / 4, .milliseconds(80))))
        let least: Duration = max(every - schedule.jitter, pressDuration) * (schedule.count - 1) + pressDuration
        guard least <= Self.replyLimit else {
            throw DomainError<AutomationReason>(subject: "\(schedule.count)x \(contact)", reason: .pastReplyDeadline(Self.replyLimit))
        }
        let initial: (start: Duration, clickState: Int64, edges: Set<Edge>) = (.zero, first, edges.union(schedule.count > 1 ? [Edge.up] : []))
        let deltas: [Duration] = (1..<schedule.count).map { _ in
            max(every + schedule.jitter * Double.random(in: -1...1, using: &generator), pressDuration)
        }
        let presses: [(start: Duration, clickState: Int64, edges: Set<Edge>)] =
            [initial]
            + Array(
                sequence(state: (remaining: deltas.enumerated().makeIterator(), last: initial)) { state in
                    guard let (index, delta) = state.remaining.next() else { return nil }
                    let next: (start: Duration, clickState: Int64, edges: Set<Edge>) = (
                        state.last.start + delta,
                        delta < interval ? state.last.clickState + 1 : 1,
                        edges.union(index < deltas.count - 1 ? [Edge.down, .up] : [Edge.down]),
                    )
                    state.last = next
                    return next
                }
            )
        guard (presses.last?.start ?? .zero) + pressDuration <= Self.replyLimit else {
            throw DomainError<AutomationReason>(subject: "\(schedule.count)x \(contact)", reason: .pastReplyDeadline(Self.replyLimit))
        }
        return Timing(presses: presses, span: span, dragSettle: dragSettle, step: step, paced: paced, walked: walked, travel: travel, isDrag: isDrag)
    }

    // --- [CONTACTS]

    private func pointerTimeline(button: CGMouseButton?, timing: Timing, pen: Bool, held: CGEventFlags) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let ends: [Int] = timing.walked.enumerated().map { index, distance in
            index + 1 + Int((Double(timing.paced - timing.walked.count) * (timing.travel > 0 ? distance / timing.travel : Double(index + 1) / Double(timing.walked.count))).rounded())
        }
        let points: [Sample] =
            Array(path.prefix(1))
            + zip(zip(path, path.dropFirst()), zip([0] + ends, ends)).flatMap { pair, bounds -> [Sample] in
                let steps = bounds.1 - bounds.0
                return (1...steps).map { move in
                    let linear = Double(move) / Double(steps)
                    let share = timing.isDrag && steps > 1 ? linear * linear * (3 - 2 * linear) : linear
                    return Sample(
                        at: pair.0.at + (pair.1.at - pair.0.at) * share,
                        pressure: pair.0.pressure.map { start in start + ((pair.1.pressure ?? start) - start) * share },
                        tilt: pair.0.tilt.map { start in start + ((pair.1.tilt ?? start) - start) * share },
                    )
                }
            }
        let types: (down: CGEventType, drag: CGEventType, up: CGEventType?) =
            switch button {
                case .none: (.mouseMoved, .mouseMoved, nil)
                case .some(.left): (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
                case .some(.right): (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
                case .some: (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
            }
        let moments: [(offset: Duration, type: CGEventType, point: Int, press: Int)] = timing.presses.enumerated().flatMap { index, press in
            let lifted: [(offset: Duration, type: CGEventType, point: Int, press: Int)] =
                if press.edges.contains(.up), let up = types.up { [(press.start + timing.span + timing.dragSettle, up, points.count - 1, index)] } else { [] }
            let moved: [(offset: Duration, type: CGEventType, point: Int, press: Int)] = points.indices.dropFirst().map { point in (press.start + timing.step * point, types.drag, point, index) }
            return button != nil && !press.edges.contains(.down) && points.count == 1 && !lifted.isEmpty
                ? lifted
                : [(press.start, press.edges.contains(.down) ? types.down : types.drag, 0, index)] + moved + lifted
        }
        return try moments.map { offset, type, point, press throws(DomainError<AutomationReason>) -> (offset: Duration, event: CGEvent) in
            let sample: Sample = points[point]
            let up: Bool = type == types.up
            let delta: SIMD2<Double> = up || point == 0 ? .zero : sample.at.rounded(.toNearestOrAwayFromZero) - points[point - 1].at.rounded(.toNearestOrAwayFromZero)
            let pressure: Double = up ? 0 : sample.pressure ?? 1
            let made = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: sample.at.x, y: sample.at.y), mouseButton: button ?? .left)
            let event = try self.event(from: made, at: nil, flags: held.union(.maskNonCoalesced))
            if pen { event.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue)) }
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y))
            guard button != nil else { return (offset, event) }
            event.setIntegerValueField(.mouseEventClickState, value: timing.presses[press].clickState)
            event.setDoubleValueField(.mouseEventPressure, value: pressure)
            guard pen else { return (offset, event) }
            event.setIntegerValueField(.tabletEventDeviceID, value: Self.tabletDeviceID)
            event.setIntegerValueField(.tabletEventPointButtons, value: up ? 0 : 1)
            event.setDoubleValueField(.tabletEventPointPressure, value: pressure)
            event.setDoubleValueField(.tabletEventTiltX, value: sample.tilt?.x ?? 0)
            event.setDoubleValueField(.tabletEventTiltY, value: sample.tilt?.y ?? 0)
            return (offset, event)
        }
    }

    private func wheelTimeline(by: SIMD2<Double>, unit: CGScrollEventUnit, timing: Timing, held: CGEventFlags) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let steps: Int = max(timing.paced, 1)
        let reached: [SIMD2<Double>] = (0...steps).map { index in (by * Double(index) / Double(steps)).rounded(.toNearestOrAwayFromZero) }
        let moments: [(offset: Duration, share: SIMD2<Double>, phase: CGScrollPhase)] = timing.presses.flatMap { press -> [(offset: Duration, share: SIMD2<Double>, phase: CGScrollPhase)] in
            let ended: [(offset: Duration, share: SIMD2<Double>, phase: CGScrollPhase)] = unit == .pixel && press.edges.contains(.up) ? [(press.start + timing.span, .zero, .ended)] : []
            return zip(reached.dropFirst(), reached).enumerated().map { index, pair in
                (press.start + timing.step * index, pair.0 - pair.1, index == 0 && press.edges.contains(.down) ? .began : .changed)
            } + ended
        }
        return try moments.map { offset, share, phase throws(DomainError<AutomationReason>) -> (offset: Duration, event: CGEvent) in
            let made = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 2, wheel1: Int32(share.y), wheel2: Int32(share.x), wheel3: 0)
            let event = try self.event(from: made, at: path.first?.at, flags: held)
            guard unit == .pixel else { return (offset, event) }
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            return (offset, event)
        }
    }

    private func keyTimeline(
        key: Key,
        presses: [(start: Duration, clickState: Int64, edges: Set<Edge>)],
        keyRepeat: (delay: Duration, interval: Duration)?,
        layout: (Character, Set<Modifier>) -> [Stroke]?,
        held: CGEventFlags,
    ) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let strokes: [Stroke] =
            switch Result(catching: { () throws(DomainError<KeyLayoutReason>) in try key.strokes(holding: modifiers, on: layout) }) {
                case .success(let strokes): strokes
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        let repeats: [Duration] =
            keyRepeat.map { keyRepeat in
                Array(sequence(first: keyRepeat.delay) { offset in offset + keyRepeat.interval }.prefix { offset in offset <= hold })
            } ?? []
        let perPress: [[(offset: Duration, event: CGEvent)]] = try presses.map { press throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] in
            let perStroke: [[(offset: Duration, event: CGEvent)]] = try strokes.enumerated().map { order, stroke throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] in
                let last: Bool = order == strokes.count - 1
                let posted: Set<Edge> =
                    switch (last, press.edges.contains(.down)) {
                        case (true, _): press.edges
                        case (false, true): Set(Edge.allCases)
                        case (false, false): []
                    }
                let downs: [Duration] = posted.contains(.down) ? [press.start] + (last ? repeats.map { offset in press.start + offset } : []) : []
                let moments: [(offset: Duration, down: Bool)] = downs.map { offset in (offset, true) } + (posted.contains(.up) ? [(press.start + (last ? hold : .zero), false)] : [])
                let typed: [(offset: Duration, event: CGEvent)] = try moments.map { offset, down throws(DomainError<AutomationReason>) -> (offset: Duration, event: CGEvent) in
                    (offset, try event(from: CGEvent(keyboardEventSource: nil, virtualKey: stroke.code, keyDown: down), at: path.first?.at, flags: stroke.flags, text: down ? stroke.text : nil))
                }
                let added: [Modifier] = Modifier.allCases.filter { modifier in stroke.flags.contains(modifier.key.flag) && !modifiers.contains(modifier) }
                return try bracket(added, holding: held, around: typed, edges: posted)
            }
            return Array(perStroke.joined())
        }
        return Array(perPress.joined())
    }

    private func textTimeline(
        text: String,
        presses: [(start: Duration, clickState: Int64, edges: Set<Edge>)],
        held: CGEventFlags,
    ) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let segments: [TextSegment] = text.unicodeInputSegments()
        let gap: Duration = segments.count > 1 ? .milliseconds(1) : .zero
        let perPress: [[(offset: Duration, event: CGEvent)]] = try presses.map { press throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] in
            let perSegment: [[(offset: Duration, event: CGEvent)]] = try segments.enumerated().map { index, segment throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] in
                let isLast = index == segments.count - 1
                let downOffset: Duration = press.start + gap * index
                let upOffset: Duration = isLast ? max(downOffset, press.start + hold) : downOffset
                let (code, payload): (CGKeyCode, Stroke.Text?) =
                    switch segment {
                        case .special(let special): (special.codes.key, nil)
                        case .unicode(let chunk): (Key.unmappedCode, .unicode(chunk))
                    }
                let downEvent: [(offset: Duration, event: CGEvent)] =
                    press.edges.contains(.down)
                    ? [(downOffset, try event(from: CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true), at: path.first?.at, flags: held, text: payload))]
                    : []
                let upEvent: [(offset: Duration, event: CGEvent)] =
                    press.edges.contains(.up)
                    ? [(upOffset, try event(from: CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false), at: path.first?.at, flags: held, text: nil))]
                    : []
                return downEvent + upEvent
            }
            return Array(perSegment.joined())
        }
        return Array(perPress.joined())
    }

    private func proximityEvents(
        pen: Bool,
        held: CGEventFlags,
        endOffset: Duration,
    ) throws(DomainError<AutomationReason>) -> (enter: [(offset: Duration, event: CGEvent)], leave: [(offset: Duration, event: CGEvent)]) {
        guard pen else { return ([], []) }
        func make(entering: Bool, offset: Duration) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
            guard edges.contains(entering ? .down : .up) else { return [] }
            let event = try self.event(from: CGEvent(source: nil), at: (entering ? path.first : path.last)?.at, flags: held)
            let capabilities = NX_TABLET_CAPABILITY_ABSXMASK | NX_TABLET_CAPABILITY_ABSYMASK | NX_TABLET_CAPABILITY_PRESSUREMASK | NX_TABLET_CAPABILITY_TILTXMASK | NX_TABLET_CAPABILITY_TILTYMASK
            event.type = .tabletProximity
            event.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
            event.setIntegerValueField(.tabletProximityEventPointerType, value: Int64(NX_TABLET_POINTER_PEN))
            event.setIntegerValueField(.tabletProximityEventDeviceID, value: Self.tabletDeviceID)
            event.setIntegerValueField(.tabletProximityEventCapabilityMask, value: Int64(capabilities))
            return [(offset, event)]
        }
        return (try make(entering: true, offset: .zero), try make(entering: false, offset: endOffset))
    }

    private func bracket(
        _ added: [Modifier],
        holding base: CGEventFlags,
        around inner: [(offset: Duration, event: CGEvent)],
        edges: Set<Edge>,
    ) throws(DomainError<AutomationReason>) -> [(offset: Duration, event: CGEvent)] {
        let all: CGEventFlags = base.union(CGEventFlags(added.map(\.key.flag)))
        let opening: [(offset: Duration, modifier: Modifier, flags: CGEventFlags)] =
            if edges.contains(.down) {
                added.indices.map { index in
                    (inner.first?.offset ?? .zero, added[index], base.union(CGEventFlags(added.prefix(index + 1).map(\.key.flag))))
                }
            } else {
                []
            }
        let reversed: [Modifier] = edges.contains(.up) ? Array(added.reversed()) : []
        let closing: [(offset: Duration, modifier: Modifier, flags: CGEventFlags)] = reversed.indices.map { index in
            (inner.last?.offset ?? hold, reversed[index], all.subtracting(CGEventFlags(reversed.prefix(index + 1).map(\.key.flag))))
        }
        let changed: [(offset: Duration, event: CGEvent)] = try (opening + closing).map { offset, modifier, flags throws(DomainError<AutomationReason>) -> (offset: Duration, event: CGEvent) in
            (offset, try event(from: CGEvent(keyboardEventSource: nil, virtualKey: modifier.key.code, keyDown: flags.contains(modifier.key.flag)), at: path.first?.at, flags: flags))
        }
        return Array(changed.prefix(opening.count)) + inner + changed.suffix(closing.count)
    }

    private func event(from made: CGEvent?, at point: SIMD2<Double>?, flags: CGEventFlags, text: Stroke.Text? = nil) throws(DomainError<AutomationReason>) -> CGEvent {
        guard let made else { throw DomainError<AutomationReason>(subject: "\(contact)", reason: .refused) }
        let own: CGEventFlags = made.type == .keyDown || made.type == .keyUp ? made.flags.intersection([.maskHelp, .maskSecondaryFn, .maskNumericPad]) : []
        made.flags = own.union(flags)
        if let point { made.location = CGPoint(x: point.x, y: point.y) }
        if let text {
            switch text {
                case .deadKey:
                    unsafe made.keyboardSetUnicodeString(stringLength: 0, unicodeString: nil)
                case .unicode(let unicode):
                    let units = Array(unicode.utf16)
                    units.withUnsafeBufferPointer { buffer in
                        unsafe made.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                    }
            }
        }
        return made
    }
}
