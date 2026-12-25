internal import Algorithms
internal import CasePaths
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Keyboard
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup enum InputContact: Hashable, Sendable, CustomStringConvertible {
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

struct InputTimeline: ~Copyable {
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

    let source: CGEventSource
    let events: [TimedEvent]
    let partials: [(index: Int, edge: ActionStep.Edge, clickState: Int64)]
    let dwellAfterLastEvent: Duration

    init(source: CGEventSource, events: [TimedEvent], partials: [(index: Int, edge: ActionStep.Edge, clickState: Int64)], dwellAfterLastEvent: Duration = .zero) {
        (self.source, self.events, self.partials, self.dwellAfterLastEvent) = (source, events, partials, dwellAfterLastEvent)
    }
}

extension InputTimeline {
    fileprivate static let tablet: Int64 = 1
    fileprivate static let tabletPoint: [(CGEventField, Int64)] = [(.mouseEventSubtype, Int64(CGEventMouseSubtype.tabletPoint.rawValue))]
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
        switch event {
        case let event?: self.init(offset: offset, event: event, transition: transition)
        case nil: throw .refused
        }
    }
}

struct Input<Point: Hashable & Sendable>: Hashable, Sendable {
    let contact: InputContact
    let path: [Point]
    let modifiers: Set<Modifier>
    let pacing: ActionStep.Pacing

    init(_ contact: InputContact, along path: [Point] = [], modifiers: Set<Modifier> = [], pacing: ActionStep.Pacing = .once) {
        (self.contact, self.path, self.modifiers, self.pacing) = (contact, path, modifiers, pacing)
    }

    var isStationaryHover: Bool { contact == .hover && path.count == 1 }

    func along<Aimed: Hashable & Sendable>(_ path: [Aimed]) -> Input<Aimed> { Input<Aimed>(contact, along: path, modifiers: modifiers, pacing: pacing) }
}

extension Input<ActionStep.PointerTarget> {
    var description: String {
        let samples: [ActionStep.Sample] = path.compactMap { target in target.point }
        let pen = samples.contains { sample in sample.pressure != nil || sample.tilt != nil }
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
        clickState first: Int64, using generator: inout some RandomNumberGenerator, source: CGEventSource? = nil, timing: ActionPolicy.InputTiming = .standard
    ) throws(AutomationError) -> [InputTimeline.TimedEvent] {
        let (hold, edges) = (pacing.hold, pacing.edges)
        let walked: [Double] = path.adjacentPairs().map { from, to in simd_distance(from.at, to.at) }.reductions(+)
        let (travelled, traced, unhurried) = (walked.last ?? 0, walked.isEmpty ? [] : path.map(\.at), min(interval / 4, timing.maximumCadence))
        let dragSteps =
            switch (hold, travelled, timing.dragStepPoints) {
            case (.zero, let distance, let step) where distance > 0 && step > 0:
                Int(exactly: min(max((distance / step).rounded(.up), Double(timing.dragStepRange.lowerBound)), Double(timing.dragStepRange.upperBound))) ?? timing.dragStepRange.upperBound
            default: 0
            }
        let (travel, framed, least, cadence, strokes, spacing): (Double, [SIMD2<Double>], Int, Duration, [Stroke], Duration) =
            switch contact {
            case .button: (travelled, traced, max(walked.count, dragSteps), unhurried, [], .zero)
            case .hover: (travelled, traced, walked.count, unhurried, [], .zero)
            case .wheel(let by, _): (max(by.x.magnitude, by.y.magnitude), path.map(\.at), 1, unhurried, [], .zero)
            case .key(let key): (0, [], 0, keyRepeat?.interval ?? .zero, try AutomationError.catching { try KeyChord(key, modifiers).strokes(on: layout) }, .zero)
            case .text(let text): (0, [], 0, keyRepeat?.interval ?? .zero, Stroke.typing(text), timing.textStrokeSpacing)
            case .modifiers: (0, [], 0, unhurried, [], .zero)
            }
        let refresh = try framed.map(frame).max() ?? .zero
        let reach = Int(exactly: (refresh > .zero ? min(hold / refresh, travel.rounded()) : 0).rounded(.down)) ?? 0
        let paced = max(least, reach)
        let span = max(hold, refresh * paced)
        let button = contact.button
        let length = max(span, spacing * max(strokes.count - 1, 0)) + (button == nil ? .zero : refresh)
        let step = span / max(paced, 1)
        let every = pacing.every ?? max(length, cadence)
        let deltas: [Duration] = (1..<pacing.count).map { _ in max(every + pacing.jitter * Double.random(in: -1...1, using: &generator), length) }
        let starts: [Duration] = deltas.reductions(Duration.zero, +)
        let clickStates: [Int64] = deltas.reductions(first) { (state: Int64, delta: Duration) -> Int64 in delta < interval ? state + 1 : 1 }
        let presses: [(start: Duration, clickState: Int64, edges: Set<ActionStep.Edge>)] =
            switch (starts.last ?? .zero) + length {
            case ...timing.replyLimit:
                starts.indices.map { (index: Int) -> (start: Duration, clickState: Int64, edges: Set<ActionStep.Edge>) in
                    let entered: Set<ActionStep.Edge> = index > 0 ? [.down] : []
                    let leaving: Set<ActionStep.Edge> = index < starts.count - 1 ? [.up] : []
                    return (starts[index], clickStates[index], edges.union(entered).union(leaving))
                }
            case _: throw .pastReplyDeadline(timing.replyLimit)
            }
        let flags = CGEventFlags(modifiers.map(\.key.flag))
        let stylus: ActionStep.Sample? = path.prefix(1).first { sample in sample.pressure != nil || sample.tilt != nil }
        let repeatable = strokes.last.map { stroke in Modifier.byCode[stroke.code] == nil && stroke.code != Key.Special.capsLock.codes.key } == true
        let repeating: [Duration] =
            (contact.key != nil && repeatable ? keyRepeat : nil).map { held in sequence(first: held.delay) { offset in offset + held.interval }.prefix { offset in offset <= hold } } ?? []
        let (down, moved, up): (CGEventType, CGEventType, CGEventType) =
            switch button {
            case nil: (.mouseMoved, .mouseMoved, .mouseMoved)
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
        let held: InputTimeline.Control? = button.map { button in .button(button, up: up) }
        let generated: [InputTimeline.TimedEvent] =
            switch contact {
            case .button, .hover:
                try presses.map { press throws(AutomationError) -> [InputTimeline.TimedEvent] in
                    let lifts = held != nil && press.edges.contains(.up)
                    let opens = !lifts || press.edges.contains(.down) || points.count > 1
                    let opening: [(offset: Duration, edge: ActionStep.Edge?, point: Int)] = opens ? [(press.start, press.edges.contains(.down) ? .down : nil, 0)] : []
                    let moving: [(offset: Duration, edge: ActionStep.Edge?, point: Int)] = points.indices.dropFirst().map { point in (press.start + step * point, nil, point) }
                    let lifted: [(offset: Duration, edge: ActionStep.Edge?, point: Int)] = lifts ? [(press.start + length, .up, points.count - 1)] : []
                    return try (opening + moving + lifted).map { offset, edge, point throws(AutomationError) -> InputTimeline.TimedEvent in
                        let sample = points[point]
                        let lifting = edge == .up
                        let (type, transition): (CGEventType, InputTimeline.Transition?) =
                            switch edge {
                            case .down?: (down, held.map(InputTimeline.Transition.press))
                            case nil: (moved, held.map(InputTimeline.Transition.update))
                            case .up?: (up, held.map(InputTimeline.Transition.release))
                            }
                        let delta: SIMD2<Double> = lifting || point == 0 ? .zero : sample.at.rounded(.toNearestOrAwayFromZero) - points[point - 1].at.rounded(.toNearestOrAwayFromZero)
                        let (pressure, touching): (Double, Int64) = lifting ? (0, 0) : (sample.pressure ?? 1, 1)
                        let shifted: [(CGEventField, Int64)] = [(.mouseEventDeltaX, Int64(delta.x)), (.mouseEventDeltaY, Int64(delta.y))]
                        let clicked: [(CGEventField, Int64)] = [(.mouseEventClickState, press.clickState)]
                        let (integers, doubles): ([(CGEventField, Int64)], [(CGEventField, Double)]) =
                            switch (button, stylus) {
                            case (nil, nil): (shifted, [])
                            case (nil, .some): (InputTimeline.tabletPoint + shifted, [])
                            case (.some, nil): (shifted + clicked, [(.mouseEventPressure, pressure)])
                            case (.some, .some):
                                (
                                    InputTimeline.tabletPoint + shifted + clicked + [(.tabletEventDeviceID, InputTimeline.tablet), (.tabletEventPointButtons, touching)],
                                    [(.mouseEventPressure, pressure), (.tabletEventPointPressure, pressure), (.tabletEventTiltX, sample.tilt?.x ?? 0), (.tabletEventTiltY, sample.tilt?.y ?? 0)]
                                )
                            }
                        let made = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: sample.at.x, y: sample.at.y), mouseButton: button ?? .left)
                        return try InputTimeline.TimedEvent(at: offset, transition, posting: made?.stamped(flags: flags.union(.maskNonCoalesced), at: nil, integers: integers, doubles: doubles))
                    }
                }.flatMap(\.self)
            case .wheel(let by, let unit):
                try presses.map { press throws(AutomationError) -> [InputTimeline.TimedEvent] in
                    let shares: [SIMD2<Double>] = (0...paced).map { index in (by * Double(index) / Double(paced)).rounded(.toNearestOrAwayFromZero) }.adjacentPairs().map { from, to in to - from }
                    let ended: [(offset: Duration, share: SIMD2<Double>, edge: ActionStep.Edge?)] = unit == .pixel && press.edges.contains(.up) ? [(press.start + span, .zero, .up)] : []
                    let turned: [(offset: Duration, share: SIMD2<Double>, edge: ActionStep.Edge?)] =
                        switch (unit, press.edges) {
                        case (.pixel, [.up]): [(press.start, .zero, .up)]
                        default: shares.indexed().map { index, share in (press.start + step * index, share, index == 0 && press.edges.contains(.down) ? .down : nil) } + ended
                        }
                    return try turned.map { offset, share, edge throws(AutomationError) -> InputTimeline.TimedEvent in
                        let (phase, transition): (CGScrollPhase, InputTimeline.Transition) =
                            switch edge {
                            case .down?: (.began, .press(.wheel))
                            case nil: (.changed, .update(.wheel))
                            case .up?: (.ended, .release(.wheel))
                            }
                        let phased: [(CGEventField, Int64)] = unit == .pixel ? [(.scrollWheelEventScrollPhase, Int64(phase.rawValue))] : []
                        let made = CGEvent(scrollWheelEvent2Source: source, units: unit, wheelCount: 2, wheel1: Int32(share.y), wheel2: Int32(share.x), wheel3: 0)
                        return try InputTimeline.TimedEvent(at: offset, unit == .pixel ? transition : nil, posting: made?.stamped(flags: flags, at: path.first?.at, integers: phased))
                    }
                }.flatMap(\.self)
            case .key, .text:
                try presses.map { press throws(AutomationError) -> [InputTimeline.TimedEvent] in
                    try strokes.indexed().map { order, stroke throws(AutomationError) -> [InputTimeline.TimedEvent] in
                        let pressed = press.start + spacing * order
                        let tapped: Set<ActionStep.Edge> = press.edges.contains(.down) ? Set(ActionStep.Edge.allCases) : []
                        let (posted, lifted, repeats): (Set<ActionStep.Edge>, Duration, [Duration]) =
                            order == strokes.indices.last ? (press.edges, max(pressed, press.start + hold), repeating) : (tapped, pressed, [])
                        let marked = stroke.flags.union(flags)
                        let struck: [InputTimeline.TimedEvent] = try posted.contains(.down) ? [keyboard(stroke.code, .down, at: pressed, flags: marked, source: source, text: stroke.text)] : []
                        let repeated: [InputTimeline.TimedEvent] = try (posted.contains(.down) ? repeats : []).map { offset throws(AutomationError) -> InputTimeline.TimedEvent in
                            try keyboard(stroke.code, .down, at: pressed + offset, flags: marked, source: source, text: stroke.text, repeating: true)
                        }
                        let raised: [InputTimeline.TimedEvent] = try posted.contains(.up) ? [keyboard(stroke.code, .up, at: lifted, flags: marked, source: source)] : []
                        return try bracket(
                            Modifier.allCases.filter { modifier in stroke.flags.contains(modifier.key.flag) && !modifiers.contains(modifier) }, holding: flags, around: struck + repeated + raised,
                            edges: posted, source: source)
                    }.flatMap(\.self)
                }.flatMap(\.self)
            case .modifiers: []
            }
        let proximal: Set<ActionStep.Edge> = stylus.map { _ in edges } ?? []
        let proximity = { (edge: ActionStep.Edge, at: SIMD2<Double>?, offset: Duration) throws(AutomationError) -> [InputTimeline.TimedEvent] in
            let (entering, transition): (Int64, InputTimeline.Transition) = edge == .down ? (1, .press(.pen)) : (0, .release(.pen))
            let stamps: [(CGEventField, Int64)] = [(.tabletProximityEventEnterProximity, entering)] + InputTimeline.penProximity
            return try [edge].filter(proximal.contains).map { _ throws(AutomationError) -> InputTimeline.TimedEvent in
                try InputTimeline.TimedEvent(at: offset, transition, posting: CGEvent(source: source)?.stamped(flags: flags, at: at, as: .tabletProximity, integers: stamps))
            }
        }
        let entered = try proximity(.down, path.first?.at, .zero)
        let left = try proximity(.up, path.last?.at, generated.last?.offset ?? .zero)
        return try bracket(
            Modifier.allCases.filter(modifiers.contains), holding: [], around: entered + generated + left, edges: edges, source: source,
            releasingAfter: isStationaryHover ? (starts.last ?? .zero) + hold : .zero)
    }

    private func bracket(
        _ added: [Modifier], holding base: CGEventFlags, around inner: [InputTimeline.TimedEvent], edges: Set<ActionStep.Edge>, source: CGEventSource?, releasingAfter minimum: Duration = .zero
    ) throws(AutomationError) -> [InputTimeline.TimedEvent] {
        let holding: [CGEventFlags] = Array(added.reductions(base) { held, modifier in held.union(modifier.key.flag) }.dropFirst())
        let leaving: [CGEventFlags] = Array(added.reversed().reductions(base.union(CGEventFlags(added.map(\.key.flag)))) { held, modifier in held.subtracting(modifier.key.flag) }.dropFirst())
        let pressed: [InputTimeline.TimedEvent] =
            try edges.contains(.down)
            ? zip(added, holding).map { modifier, held throws(AutomationError) -> InputTimeline.TimedEvent in
                try keyboard(modifier.key.code, .down, at: inner.first?.offset ?? .zero, flags: held, source: source)
            } : []
        let released: [InputTimeline.TimedEvent] =
            try edges.contains(.up)
            ? zip(added.reversed(), leaving).map { modifier, held throws(AutomationError) -> InputTimeline.TimedEvent in
                try keyboard(modifier.key.code, .up, at: max(minimum, inner.last?.offset ?? pacing.hold), flags: held, source: source)
            } : []
        return pressed + inner + released
    }

    private func keyboard(
        _ code: CGKeyCode, _ edge: ActionStep.Edge, at offset: Duration, flags: CGEventFlags, source: CGEventSource?, text: Stroke.Text? = nil, repeating: Bool = false
    ) throws(AutomationError) -> InputTimeline.TimedEvent {
        let modifier: CGEventFlags? = Modifier.byCode[code]
        let control: InputTimeline.Control = modifier.map { flag in .modifier(code, flag.rawValue) } ?? .key(code)
        let transition: InputTimeline.Transition =
            switch (edge, repeating) {
            case (.down, false): .press(control)
            case (.down, true): .update(control)
            case (.up, _): .release(control)
            }
        let made = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge == .down).map { (made: CGEvent) -> CGEvent in
            let active = modifier.map { flag in edge == .down ? flags.union(flag) : flags.subtracting(flag) } ?? flags
            let event = made.stamped(
                flags: ([CGEventType.keyDown, .keyUp].contains(made.type) ? made.flags.intersection([.maskHelp, .maskSecondaryFn, .maskNumericPad]) : []).union(active), at: path.first?.at,
                integers: repeating ? [(.keyboardEventAutorepeat, 1)] : [])
            switch (code, text) {
            case (Key.unmappedCode, .unicode(let unicode)):
                let units = Array(unicode.utf16)
                unsafe event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            default: ()
            }
            return event
        }
        return try InputTimeline.TimedEvent(at: offset, transition, posting: made)
    }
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
        _ = point.map { at in location = CGPoint(x: at.x, y: at.y) }
        type = kind ?? type
        integers.forEach { field, value in setIntegerValueField(field, value: value) }
        doubles.forEach { field, value in setDoubleValueField(field, value: value) }
        return self
    }
}
