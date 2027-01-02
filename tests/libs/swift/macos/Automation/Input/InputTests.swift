internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Desktop
internal import Keyboard
internal import Pointer
internal import PropertyBased
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let downs: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
private let ups: Set<CGEventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
private let moves: Set<CGEventType> = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved]

private let modifierKeys: [Modifier: (code: Int64, flag: CGEventFlags)] = [
    .command: (55, .maskCommand), .shift: (56, .maskShift), .option: (58, .maskAlternate), .control: (59, .maskControl), .function: (63, .maskSecondaryFn)
]

private let keys: [(key: Key, strokes: Int)] = [(.character("a"), 1), (.character("A"), 1), (.character("é"), 2), (.code(48), 1)]

private let layout: @Sendable (Character, Set<Modifier>) -> [Stroke]? = { character, _ in
    switch character {
    case "a": [Stroke(code: 0, flags: [], text: .unicode("a"))]
    case "A": [Stroke(code: 0, flags: .maskShift, text: .unicode("A"))]
    case "é": [Stroke(code: 14, flags: .maskAlternate, text: .deadKey), Stroke(code: 14, flags: [], text: .unicode("é"))]
    default: nil
    }
}

private let buttons: [InputContact] = [.button(.left), .button(.right), .button(.center)]
private let edges: [ActionStep.Edge?] = [nil, .down, .up]

private let pressureStep: Double = 1.0 / 255
private let tiltStep: Double = 1.0 / 32767

private let draws = zip(
    Gen.int(in: 0...11), Gen.int(in: 0...800), Gen.int(in: 1...4), Gen.int(in: 0...600).optional, Gen.int(in: 0...120), Gen.double(in: -400...400).simd2.array(of: 2...10),
    Gen<Modifier>.case.set(ofAtMost: 0...3)
).map { (draw: (Int, Int, Int, Int?, Int, [SIMD2<Double>], Set<Modifier>)) -> Draw in
    Draw(variant: draw.0, hold: draw.1, count: draw.2, extra: draw.3, jitter: draw.4, points: draw.5, modifiers: draw.6)
}

private let hosts = zip(Gen.int(in: 100...900), Gen.int(in: 100...600), Gen.int(in: 15...100), Gen.int(in: 4...34), Gen.uint64()).map { (host: (Int, Int, Int, Int, UInt64)) -> Host in
    Host(interval: .milliseconds(host.0), delay: .milliseconds(host.1), repeatInterval: .milliseconds(host.2), frame: .milliseconds(host.3), seed: host.4)
}

enum Shape: CaseIterable, Sendable {
    case clicks
    case stroke
    case drag
    case hover
    case pixels
    case lines
    case key
}

struct Draw: Sendable {
    let variant: Int
    let hold: Int
    let count: Int
    let extra: Int?
    let jitter: Int
    let points: [SIMD2<Double>]
    let modifiers: Set<Modifier>
}

struct Host: Sendable {
    let interval: Duration
    let delay: Duration
    let repeatInterval: Duration
    let frame: Duration
    let seed: UInt64
}

private func input(_ shape: Shape, _ draw: Draw, edge: ActionStep.Edge? = nil) -> Input<ActionStep.Sample> {
    let hold: Duration = .milliseconds(draw.hold)
    let every: Duration? = draw.extra.map { (extra: Int) -> Duration in .milliseconds(draw.hold + draw.jitter + extra) }
    let run = ActionStep.PressTiming(hold: hold, count: draw.count, every: every, jitter: every == nil ? .zero : .milliseconds(draw.jitter), edge: edge)
    let single = ActionStep.PressTiming(hold: hold, edge: edge)
    let point: [ActionStep.Sample] = [ActionStep.Sample(at: draw.points[0], pressure: nil, tilt: nil)]
    let line: [ActionStep.Sample] = draw.points.map { (at: SIMD2<Double>) -> ActionStep.Sample in ActionStep.Sample(at: at, pressure: nil, tilt: nil) }
    let pen: [ActionStep.Sample] = draw.points.enumerated().map { (index: Int, at: SIMD2<Double>) -> ActionStep.Sample in
        let tilt: SIMD2<Double> = SIMD2(0.3, -0.2) * Double(index % 3)
        return ActionStep.Sample(at: at, pressure: Double(index + 1) / Double(draw.points.count), tilt: tilt)
    }
    let button = buttons[draw.variant % buttons.count]
    let by = SIMD3<Double>(draw.points[1].x, draw.points[1].y + (draw.points[1].y < 0 ? -1 : 1), 0)
    return switch shape {
    case .clicks: Input(button, along: point, modifiers: draw.modifiers, timing: run)
    case .stroke: Input(.button(.left), along: pen, modifiers: draw.modifiers, timing: single)
    case .drag: Input(button, along: line, modifiers: draw.modifiers, timing: single)
    case .hover: Input(.hover, along: line, modifiers: draw.modifiers, timing: single)
    case .pixels: Input(.wheel(by: by, unit: .pixel), along: point, modifiers: draw.modifiers, timing: run)
    case .lines: Input(.wheel(by: by, unit: .line), along: point, modifiers: draw.modifiers, timing: run)
    case .key: Input(.key(keys[draw.variant % keys.count].key), modifiers: draw.modifiers, timing: run)
    }
}

private func timeline(of input: Input<ActionStep.Sample>, _ host: Host) throws(AutomationError) -> [InputTimeline.TimedEvent] {
    var generator = Xoshiro(seed: (host.seed, 1, 2, 3))
    return try input.timeline(doubleClick: host.interval, keyRepeat: (host.delay, host.repeatInterval), frame: { _ in host.frame }, layout: layout, clickState: 1, using: &generator).events
}

private func at(_ event: CGEvent) -> SIMD2<Double> { SIMD2(event.location.x, event.location.y) }
private func field(_ field: CGEventField, of events: [CGEvent]) -> [Int64] { events.map { (event: CGEvent) -> Int64 in event.getIntegerValueField(field) } }
private func events(_ timed: [InputTimeline.TimedEvent], among types: Set<CGEventType>) -> [InputTimeline.TimedEvent] { timed.filter { sample in types.contains(sample.event.type) } }

private func scrolls(of wheel: Input<ActionStep.Sample>, _ host: Host) throws(AutomationError) -> [[CGEvent]] {
    let scrolled: [CGEvent] = events(try timeline(of: wheel, host), among: [.scrollWheel]).map(\.event)
    let each: Int = max(scrolled.count / wheel.timing.count, 1)
    return stride(from: 0, to: scrolled.count, by: each).map { (start: Int) -> [CGEvent] in Array(scrolled[start..<min(start + each, scrolled.count)]) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct InputTests {

    // --- [TIMELINE]

    @Test(arguments: Shape.allCases) func everyControlATimelineHoldsItPressedBeforeAndReleasesAfter(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let transitions: [InputTimeline.Transition] = try timeline(of: input(shape, draw), host).compactMap(\.transition)
                let (held, strayed): (Set<InputTimeline.Control>, Int) = transitions.reduce(([], 0)) { (state: (Set<InputTimeline.Control>, Int), transition: InputTimeline.Transition) in
                    let control = transition.control
                    return switch transition.phase {
                    case .press: (state.0.union([control]), state.1 + (state.0.contains(control) ? 1 : 0))
                    case .update: (state.0, state.1 + (state.0.contains(control) ? 0 : 1))
                    case .release: (state.0.subtracting([control]), state.1 + (state.0.contains(control) ? 0 : 1))
                    }
                }
                expectNoDifference([held.count, strayed], [0, 0])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: Shape.allCases) func neverStepsBackInTime(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let offsets: [Duration] = try timeline(of: input(shape, draw), host).map(\.offset)
                expectNoDifference(offsets, offsets.sorted())
                expectNoDifference(offsets.first, .zero)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: Shape.allCases) func bracketsHeldModifiersWithFlagsChanged(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let posted: [CGEvent] = try timeline(of: input(shape, draw), host).map(\.event)
                let held: [(code: Int64, flag: CGEventFlags)] = draw.modifiers.compactMap { (modifier: Modifier) -> (code: Int64, flag: CGEventFlags)? in modifierKeys[modifier] }
                let flags = CGEventFlags(held.map(\.flag))
                let codes: Set<Int64> = Set(held.map(\.code))
                let (opening, closing): ([CGEvent], [CGEvent]) = (Array(posted.prefix(held.count)), Array(posted.suffix(held.count)))
                let inner: [CGEvent] = Array(posted.dropFirst(held.count).dropLast(held.count))
                expectNoDifference(Set((opening + closing).map(\.type)).subtracting([.flagsChanged]), [])
                expectNoDifference(Set(field(.keyboardEventKeycode, of: opening)), codes)
                expectNoDifference(Set(field(.keyboardEventKeycode, of: closing)), codes)
                #expect(inner.allSatisfy { (event: CGEvent) -> Bool in event.flags.contains(flags) })
                #expect(closing.last.map { (event: CGEvent) -> Bool in event.flags.isDisjoint(with: flags) } ?? true)
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [POINTER]

    @Test func releasesTheHeldPressWithItsClickState() throws {
        let release = Input(.button(.left), along: [ActionStep.Sample(at: SIMD2(40, 25))], timing: ActionStep.PressTiming(hold: .milliseconds(30), edge: .up))
        var generator = Xoshiro(seed: (1, 2, 3, 4))
        let timed = try release.timeline(
            doubleClick: .milliseconds(500), keyRepeat: (.milliseconds(250), .milliseconds(33)), frame: { _ in .seconds(1) / 120 }, layout: layout, clickState: 2, using: &generator
        ).events
        let released: [CGEvent] = events(timed, among: ups).map(\.event)
        expectNoDifference(events(timed, among: downs).count, 0)
        expectNoDifference(field(.mouseEventClickState, of: released), [2])
    }

    @Test(arguments: [Shape.clicks, .stroke, .drag]) func pairsEveryPressWithOneReleaseAndNoEventNumber(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let pressing = input(shape, draw)
                let presses: [CGEvent] = events(try timeline(of: pressing, host), among: downs.union(ups)).map(\.event)
                let order: [Bool] = presses.map { (event: CGEvent) -> Bool in downs.contains(event.type) }
                expectNoDifference(order, Array(repeating: [true, false], count: pressing.timing.count).flatMap(\.self))
                expectNoDifference(field(.mouseEventNumber, of: presses), Array(repeating: 0, count: presses.count))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [Shape.clicks, .drag]) func pressesAMouseButtonAtFullPressureAndReleasesItAtNone(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let posted: [CGEvent] = try timeline(of: input(shape, draw), host).map(\.event)
                let pressing: [Double] = posted.filter { (event: CGEvent) -> Bool in downs.union(moves).contains(event.type) }.map { (event: CGEvent) -> Double in
                    event.getDoubleValueField(.mouseEventPressure)
                }
                let released: [Double] = posted.filter { (event: CGEvent) -> Bool in ups.contains(event.type) }.map { (event: CGEvent) -> Double in event.getDoubleValueField(.mouseEventPressure) }
                expectNoDifference(Set(pressing), [1])
                expectNoDifference(Set(released), [0])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func raisesClickStateOnlyWithinTheDoubleClickInterval() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let timed = try timeline(of: input(.clicks, draw), host)
                let pressed: [InputTimeline.TimedEvent] = events(timed, among: downs)
                let released: [CGEvent] = events(timed, among: ups).map(\.event)
                let gaps: [Duration] = zip(pressed.dropFirst(), pressed).map { (later: InputTimeline.TimedEvent, earlier: InputTimeline.TimedEvent) -> Duration in later.offset - earlier.offset }
                let states: [Int64] =
                    [Int64(1)]
                    + Array(
                        Swift.sequence(state: (gaps: gaps.makeIterator(), current: Int64(1))) { state in
                            let gap = state.gaps.next()
                            return gap.map { gap in
                                state.current = gap < host.interval ? state.current + 1 : 1
                                return state.current
                            }
                        })
                expectNoDifference(field(.mouseEventClickState, of: pressed.map(\.event)), states)
                expectNoDifference(field(.mouseEventClickState, of: released), states)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func spacesPressesByTheScheduleAndHoldsEachForTheHold() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let clicks = input(.clicks, draw)
                let timed = try timeline(of: clicks, host)
                let pressed: [Duration] = events(timed, among: downs).map(\.offset)
                let released: [Duration] = events(timed, among: ups).map(\.offset)
                let gaps: [Duration] = zip(pressed.dropFirst(), pressed).map { (later: Duration, earlier: Duration) -> Duration in later - earlier }
                let held: [Duration] = zip(released, pressed).map { (up: Duration, down: Duration) -> Duration in up - down }
                let (hold, jitter): (Duration, Duration) = (clicks.timing.hold, clicks.timing.jitter)
                let scheduled: Bool = gaps.allSatisfy { (gap: Duration) -> Bool in
                    clicks.timing.every.map { every in gap >= every - jitter && gap <= every + jitter } ?? (gap >= hold && (hold >= host.interval || gap < host.interval))
                }
                #expect(scheduled)
                expectNoDifference(held, Array(repeating: hold, count: pressed.count))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [Shape.stroke, .drag, .hover]) func movesThroughEveryPointOfThePathNoTwoMovesInsideOneFrame(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let moving = input(shape, draw)
                let pointed: [InputTimeline.TimedEvent] = events(try timeline(of: moving, host), among: downs.union(moves))
                let reached: [SIMD2<Double>] = pointed.map { sample in at(sample.event) }
                let visits: [Int?] = moving.path.map { (sample: ActionStep.Sample) -> Int? in
                    reached.firstIndex { (point: SIMD2<Double>) -> Bool in ((point - sample.at) * (point - sample.at)).sum() < 1e-12 }
                }
                let offsets: [Duration] = pointed.map(\.offset)
                let gaps: [Duration] = zip(offsets.dropFirst(), offsets).map { (later: Duration, earlier: Duration) -> Duration in later - earlier }
                #expect(visits.allSatisfy { (visit: Int?) -> Bool in visit != nil }, "path \(moving.path.map(\.at)) against moves \(reached)")
                expectNoDifference(visits.compactMap(\.self), visits.compactMap(\.self).sorted())
                #expect(gaps.allSatisfy { (gap: Duration) -> Bool in gap >= host.frame - .nanoseconds(1) }, "gaps \(gaps) under the frame \(host.frame)")
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [Shape.stroke, .drag, .hover]) func carriesThePointerDeltaOfEachMoveSummingToThePath(shape: Shape) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let moving = input(shape, draw)
                let pointed: [CGEvent] = events(try timeline(of: moving, host), among: downs.union(moves).union(ups)).map(\.event)
                let ends: (first: SIMD2<Double>, last: SIMD2<Double>) = (try #require(moving.path.first).at, try #require(moving.path.last).at)
                let travelled: SIMD2<Double> = ends.last.rounded(.toNearestOrAwayFromZero) - ends.first.rounded(.toNearestOrAwayFromZero)
                let summed: [Int64] = [field(.mouseEventDeltaX, of: pointed).reduce(0, +), field(.mouseEventDeltaY, of: pointed).reduce(0, +)]
                expectNoDifference(summed, [Int64(travelled.x), Int64(travelled.y)])
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [PEN]

    @Test func aPenEasesPressureAndTiltBetweenItsPointsAndLiftsWhereItEnded() throws {
        let path = [ActionStep.Sample(at: SIMD2(0, 0), pressure: 0.25), ActionStep.Sample(at: SIMD2(8, 0), pressure: 0.75, tilt: SIMD2(0.5, -0.25)), ActionStep.Sample(at: SIMD2(16, 0), pressure: 1)]
        var generator = Xoshiro(seed: (1, 2, 3, 4))
        let timed = try Input(.button(.left), along: path).timeline(
            doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: layout, clickState: 1, using: &generator,
            policy: ActionPolicy.InputTiming(dragStepPoints: 1, dragStepRange: 8...8)
        ).events
        let touching: [CGEvent] = events(timed, among: downs.union(moves)).map(\.event)
        let readings: [[Double]] = [0, 2, 4, 6, 8].map { (index: Int) -> [Double] in
            [CGEventField.mouseEventPressure, .tabletEventTiltX, .tabletEventTiltY].map { (field: CGEventField) -> Double in touching[index].getDoubleValueField(field) }
        }
        let expected: [[Double]] = [[0.25, 0, 0], [0.5, 0.25, -0.125], [0.75, 0.5, -0.25], [0.875, 0.25, -0.125], [1, 0, 0]]
        let isEased: Bool = zip(readings.joined(), expected.joined()).allSatisfy { (reading: Double, expected: Double) -> Bool in (reading - expected).magnitude <= pressureStep }
        #expect(isEased, "readings \(readings)")
        let lifted: [CGEvent] = events(timed, among: ups.union([.tabletProximity])).map(\.event)
        expectNoDifference(lifted.map(at), [SIMD2(0, 0), SIMD2(16, 0), SIMD2(16, 0)])
        expectNoDifference(field(.tabletProximityEventEnterProximity, of: lifted), [1, 0, 0])
    }

    @Test(arguments: edges) func postsOnlyTheEdgesAStrokeHolds(edge: ActionStep.Edge?) async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let posted: [CGEvent] = try timeline(of: input(.stroke, draw, edge: edge), host).map(\.event)
                let (down, up): (Int, Int) = (edge == .up ? 0 : 1, edge == .down ? 0 : 1)
                let proximity: [Int64] = field(.tabletProximityEventEnterProximity, of: posted.filter { (event: CGEvent) -> Bool in event.type == .tabletProximity })
                expectNoDifference(posted.count { (event: CGEvent) -> Bool in event.type == .leftMouseDown }, down)
                expectNoDifference(posted.count { (event: CGEvent) -> Bool in event.type == .leftMouseUp }, up)
                expectNoDifference(proximity, Array(repeating: 1, count: down) + Array(repeating: 0, count: up))
                expectNoDifference(posted.count { (event: CGEvent) -> Bool in event.type == .flagsChanged }, draw.modifiers.count * (down + up))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aPenComesNearBeforeItTouchesAndLeavesAfterItLifts() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let stroke = input(.stroke, draw)
                let posted: [CGEvent] = try timeline(of: stroke, host).map(\.event).filter { (event: CGEvent) -> Bool in event.type != .flagsChanged }
                let ends: [CGEvent] = [try #require(posted.first), try #require(posted.last)]
                expectNoDifference(ends.map(\.type), [.tabletProximity, .tabletProximity])
                expectNoDifference(ends.map(at), [try #require(stroke.path.first).at, try #require(stroke.path.last).at])
                expectNoDifference(Set(field(.tabletProximityEventPointerType, of: ends)), [Int64(NSEvent.PointingDeviceType.pen.rawValue)])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aPenCarriesThePressureAndTiltOfEachPointAndLiftsAtNone() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let stroke = input(.stroke, draw)
                let timed = try timeline(of: stroke, host)
                let touching: [CGEvent] = events(timed, among: downs.union(moves)).map(\.event)
                let strayed: [ActionStep.Sample] = stroke.path.filter { (sample: ActionStep.Sample) -> Bool in
                    let reached: CGEvent? = touching.first { (event: CGEvent) -> Bool in ((at(event) - sample.at) * (at(event) - sample.at)).sum() < 1e-12 }
                    let pressure: Double = reached?.getDoubleValueField(.mouseEventPressure) ?? .infinity
                    let tilt: SIMD2<Double> = SIMD2(reached?.getDoubleValueField(.tabletEventTiltX) ?? .infinity, reached?.getDoubleValueField(.tabletEventTiltY) ?? .infinity)
                    let stated: (pressure: Double, tilt: SIMD2<Double>) = (sample.pressure ?? 0, sample.tilt ?? .zero)
                    return (pressure - stated.pressure).magnitude > pressureStep || (tilt.x - stated.tilt.x).magnitude > tiltStep || (tilt.y - stated.tilt.y).magnitude > tiltStep
                }
                expectNoDifference(strayed, [])
                expectNoDifference(Set(field(.mouseEventSubtype, of: touching)), [Int64(NSEvent.EventSubtype.tabletPoint.rawValue)])
                expectNoDifference(events(timed, among: ups).map { (sample: InputTimeline.TimedEvent) -> Double in sample.event.getDoubleValueField(.mouseEventPressure) }, [0])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func anEraserHoversWithItsTiltAndNoContact() throws {
        let path = [ActionStep.Sample(at: SIMD2(0, 0), tilt: SIMD2(0.5, 0), rotation: 90), ActionStep.Sample(at: SIMD2(8, 0), tilt: SIMD2(0.5, 0), rotation: 180)]
        var generator = Xoshiro(seed: (1, 2, 3, 4))
        let posted = try Input(.hover, along: path, stylus: .init(pointingDevice: .eraser, deviceID: 7)).timeline(
            doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: layout, clickState: 1, using: &generator
        ).events.map(\.event)
        let near = posted.filter { (event: CGEvent) -> Bool in event.type == .tabletProximity }
        expectNoDifference(field(.tabletProximityEventPointerType, of: near), Array(repeating: Int64(NSEvent.PointingDeviceType.eraser.rawValue), count: 2))
        expectNoDifference(field(.tabletProximityEventDeviceID, of: near), [7, 7])
        let moved = posted.filter { (event: CGEvent) -> Bool in event.type == .mouseMoved }
        expectNoDifference(Set(field(.tabletEventPointButtons, of: moved)), [0])
        expectNoDifference(Set(moved.map { (event: CGEvent) -> Double in event.getDoubleValueField(.mouseEventPressure) }), [0])
        expectNoDifference([moved.first, moved.last].map { (event: CGEvent?) -> Double? in event?.getDoubleValueField(.tabletEventRotation).rounded() }, [90, 180])
    }

    // --- [KEYBOARD]

    @Test func stampsOnlyAdditionalHeldKeyDownsAsAutorepeat() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let held = input(.key, draw)
                let posted: [CGEvent] = try timeline(of: held, host).map(\.event)
                let strokes: Int = keys[draw.variant % keys.count].strokes
                let ratio: Double = (held.timing.hold - host.delay) / host.repeatInterval
                let repeats: Int = held.timing.hold < host.delay ? 0 : Int(ratio) + 1
                expectNoDifference(posted.count { (event: CGEvent) -> Bool in event.type == .keyDown }, held.timing.count * (strokes + repeats))
                expectNoDifference(posted.count { (event: CGEvent) -> Bool in event.type == .keyUp }, held.timing.count * strokes)
                expectNoDifference(field(.keyboardEventAutorepeat, of: posted).filter { $0 != 0 }, Array(repeating: 1, count: held.timing.count * repeats))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func pacesPressesOfAKeyAtTheKeyRepeatIntervalWhereNoEveryIsGiven() throws {
        let tab = Input<ActionStep.Sample>(.key(.special(.tab)), timing: ActionStep.PressTiming(count: 3))
        var generator = Xoshiro(seed: (1, 2, 3, 4))
        let timed = try tab.timeline(
            doubleClick: .milliseconds(500), keyRepeat: (.milliseconds(250), .milliseconds(33)), frame: { _ in .seconds(1) / 120 }, layout: layout, clickState: 1, using: &generator
        ).events
        let pressed: [Duration] = events(timed, among: [.keyDown]).map(\.offset)
        expectNoDifference(zip(pressed.dropFirst(), pressed).map { (later: Duration, earlier: Duration) -> Duration in later - earlier }, [.milliseconds(33), .milliseconds(33)])
    }

    // --- [SCROLL]

    @Test(
        arguments: [(.pixels, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventPointDeltaAxis1), (.lines, .scrollWheelEventDeltaAxis2, .scrollWheelEventDeltaAxis1)]
            as [(Shape, CGEventField, CGEventField)]) func eachPressScrollsTheWholeDistanceInWholeUnits(shape: Shape, horizontal: CGEventField, vertical: CGEventField) async
    {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                let wheel = input(shape, draw)
                let by = try #require(wheel.contact.wheel).by
                let scrolled: [[Int64]] = try scrolls(of: wheel, host).map { (press: [CGEvent]) -> [Int64] in [field(horizontal, of: press).reduce(0, +), field(vertical, of: press).reduce(0, +)] }
                expectNoDifference(scrolled, Array(repeating: [Int64(by.x.rounded()), Int64(by.y.rounded())], count: wheel.timing.count))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func eachPressOfAPixelScrollIsOneGestureThatMovesUntilItEnds() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in
                try scrolls(of: input(.pixels, draw), host).forEach { (press: [CGEvent]) in
                    let phases: [Int64] = field(.scrollWheelEventScrollPhase, of: press)
                    let changed: [CGScrollPhase] = Array(repeating: .changed, count: max(press.count - 2, 0))
                    let moved: [Bool] = zip(field(.scrollWheelEventPointDeltaAxis1, of: press), field(.scrollWheelEventPointDeltaAxis2, of: press)).map { (y: Int64, x: Int64) -> Bool in
                        (x, y) != (0, 0)
                    }
                    expectNoDifference(phases, ([.began] + changed + [.ended]).map { (phase: CGScrollPhase) -> Int64 in Int64(phase.rawValue) })
                    expectNoDifference(moved, Array(repeating: true, count: press.count - 1) + [false])
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aScrollTurnsTheDepthAxis() throws {
        var generator = Xoshiro(seed: (1, 2, 3, 4))
        let turned = try Input(.wheel(by: SIMD3(0, 0, -12), unit: .pixel), along: [ActionStep.Sample(at: .zero)]).timeline(
            doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: layout, clickState: 1, using: &generator
        ).events.map(\.event)
        let fields: [CGEventField] = [.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventPointDeltaAxis3]
        expectNoDifference(fields.map { (axis: CGEventField) -> Int64 in field(axis, of: turned).reduce(0, +) }, [0, 0, -12])
    }

    @Test func aLineScrollStatesNoPhaseAsAWheelDoes() async {
        await propertyCheck(
            input: draws, hosts,
            perform: { (draw: Draw, host: Host) in expectNoDifference(Set(field(.scrollWheelEventScrollPhase, of: try scrolls(of: input(.lines, draw), host).flatMap(\.self))), [0]) },
            sourceLocation: #Testing::sourceLocation)
    }
}
