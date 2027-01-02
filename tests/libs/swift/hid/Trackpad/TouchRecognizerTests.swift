internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Pointer
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Touch: Sendable {
    let id: Int32
    let x: Double
    var y = 0.5
    var state = MultitouchContact.State.touching
    var majorAxis = 10.0
    var fingerID: Int32?

    var contact: MultitouchContact { MultitouchContact(pathID: id, fingerID: fingerID ?? id, state: state, position: CGPoint(x: x, y: y), majorAxis: majorAxis) }
}

private func pair(_ first: Double, _ second: Double, y: Double = 0.5) -> [Touch] { [Touch(id: 1, x: first, y: y), Touch(id: 2, x: second, y: y)] }

private let (landed, travelled) = (pair(0.3, 0.5) + [Touch(id: 3, x: 0.7)], pair(0.4, 0.6) + [Touch(id: 3, x: 0.8)])

private let endings: [(touches: [Touch], transition: TouchRecognizer.Transition)] = [
    ([Touch(id: 9, x: 0.5, majorAxis: 30)], .ended(.contactCountChanged(to: 0))), ([Touch(id: 3, x: 0.8, state: .breakTouch), Touch(id: 3, x: 0.8, state: .breakTouch)], .cancelled(.selectionChanged)),
    (travelled + [Touch(id: 3, x: 0.8, state: .breakTouch)], .cancelled(.selectionChanged)), (pair(0.4, 0.6) + [Touch(id: 3, x: 0.8, fingerID: 4)], .cancelled(.contactReplaced)),
    (pair(0.4, 0.6) + [Touch(id: 4, x: 0.8, fingerID: 3)], .cancelled(.contactReplaced)), (pair(0.4, 0.6) + [Touch(id: 3, x: 0.8, state: .init(rawValue: .max))], .cancelled(.selectionChanged)),
    ([], .ended(.lifted)), (pair(0.4, 0.6), .ended(.contactCountChanged(to: 2))), (pair(0.4, 0.6) + [Touch(id: 4, x: 0.8)], .cancelled(.contactReplaced)),
    (pair(0.4, 0.6) + [Touch(id: 3, x: 0.8, state: .makeTouch)], .cancelled(.contactReplaced)), (pair(0.4, 0.6) + [Touch(id: 2, x: 0.8)], .cancelled(.selectionChanged)),
    (pair(0.4, 0.6) + [Touch(id: 3, x: 0.8, majorAxis: 30)], .cancelled(.selectionChanged)), (pair(0.4, 0.6) + [Touch(id: 3, x: .nan)], .cancelled(.selectionChanged))
]

private let excluded = [Touch(id: 9, x: 0.01, state: .makeTouch), Touch(id: 9, x: 0.5, majorAxis: 22), Touch(id: 9, x: 0.5, state: .hoverInRange)]

extension TouchRecognizer {
    fileprivate static func recognizing(_ order: [Gesture] = Gesture.allCases, _ edit: (inout Configuration) -> Void = { _ in }) -> Self {
        var configuration = Configuration()
        configuration.recognitionOrder = order
        edit(&configuration)
        return Self(deviceID: 1, configuration: configuration)
    }

    fileprivate mutating func receive(_ touches: [Touch], at milliseconds: Int, number: UInt64? = nil, from device: MultitouchDevice.ID = 1, admitting: (Event) -> Bool = { _ in true }) -> Event? {
        let frame = MultitouchDevice.Frame(deviceID: device, contacts: touches.map(\.contact), timestamp: .milliseconds(milliseconds), number: number ?? UInt64(milliseconds))
        return process(frame, admitting: admitting)
    }

    fileprivate static func swiping() throws -> Self {
        var recognizer = recognizing([.swipe])
        #expect(recognizer.receive(landed, at: 0) == nil)
        let began = recognizer.receive(travelled, at: 50)
        try #require(began?.transition == .began)
        return recognizer
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TouchRecognizerTests {

    // --- [EVENTS]

    @Test func reverseLandingAndSkippedNumbersKeepAllThreeOrigins() throws {
        var recognizer = TouchRecognizer.recognizing([.swipe])
        let first = landed.reversed().map { touch in Touch(id: touch.id, x: touch.x, state: .makeTouch) }
        #expect(recognizer.receive(first, at: 0, number: 1) == nil)
        #expect(recognizer.receive(first, at: 10, number: 2) == nil)
        expectNoDifference(recognizer.contacts.map(\.pathID), [1, 2, 3])
        let travelledFrame = recognizer.receive(travelled, at: 100, number: 90)
        let event = try #require(travelledFrame)
        expectNoDifference(event.startedAt, .zero)
        expectNoDifference(event.number, 90)
        expectNoDifference(event.fingerCount, 3)
        expectNoDifference(event.transition, .began)
        #expect(abs(event.translation.dx - 0.1) < 1e-9)
    }

    @Test(arguments: [(0.08, true), (0.6, false)]) func aPinchUsesTheRelativeChangeInSpan(threshold: Double, begins: Bool) {
        var recognizer = TouchRecognizer.recognizing([.pinch]) { configuration in configuration.pinchThreshold = threshold }
        #expect(recognizer.receive(pair(0.4, 0.6), at: 0) == nil)
        #expect(recognizer.receive(pair(0.4, 0.6), at: 50) == nil)
        let event = recognizer.receive(pair(0.35, 0.65), at: 100)
        expectNoDifference(event?.gesture, begins ? .pinch : nil)
        expectNoDifference(event.map { event in (event.scale * 100).rounded() }, begins ? 150 : nil)
    }

    @Test(arguments: [[TouchRecognizer.Gesture.pinch, .swipe], [.pinch, .pinch, .swipe, .swipe]]) func eachCandidateIsOfferedOnceInOrderUntilOneIsAdmitted(_ priority: [TouchRecognizer.Gesture]) throws
    {
        var (recognizer, offered) = (TouchRecognizer.recognizing(priority), [TouchRecognizer.Event]())
        #expect(recognizer.receive(pair(0.4, 0.6), at: 0) == nil)
        let swipe = recognizer.receive(pair(0.4, 0.8).reversed(), at: 100) { proposal in
            offered.append(proposal)
            return proposal.gesture == .swipe
        }
        expectNoDifference(offered.map(\.gesture), [.pinch, .swipe])
        let began = try #require(swipe)
        expectNoDifference(began.transition, .began)
        #expect(abs(began.scale - 2) < 1e-9)
        #expect(abs(began.translation.dx - 0.1) < 1e-9)
        #expect(abs(try #require(began.velocity).vector.dx - 1) < 1e-9)
    }

    @Test func aLiftKeepsItsLastVelocityAndWhenItWasMeasured() throws {
        var recognizer = TouchRecognizer.recognizing([.swipe])
        _ = recognizer.receive(pair(0.4, 0.6), at: 0)
        _ = recognizer.receive(pair(0.5, 0.7), at: 100)
        let liftedEvent = recognizer.receive([], at: 110)
        let lifted = try #require(liftedEvent)
        expectNoDifference(lifted.phase, .ended)
        expectNoDifference(lifted.timestamp, .milliseconds(110))
        let release = try #require(lifted.releaseVelocity)
        expectNoDifference(release.measuredAt, .milliseconds(100))
        #expect(abs(release.vector.dx - 1) < 1e-9)
    }

    // --- [FRAMES]

    @Test func staleAndForeignFramesChangeNothingAndEqualTimesCarryNoVelocity() throws {
        var recognizer = try TouchRecognizer.swiping()
        #expect(recognizer.receive([], at: 50) == nil)
        #expect(recognizer.receive([], at: 40, number: 99) == nil)
        #expect(recognizer.receive([], at: 60, from: 2) == nil)
        let equalEvent = recognizer.receive(pair(0.5, 0.7) + [Touch(id: 3, x: 0.9)], at: 50, number: 59)
        let equal = try #require(equalEvent)
        expectNoDifference(equal.number, 59)
        expectNoDifference(equal.transition, .changed)
        #expect(abs(equal.translation.dx - 0.2) < 1e-9)
        expectNoDifference(equal.velocity, nil)
        let stillEvent = recognizer.receive(pair(0.5, 0.7) + [Touch(id: 3, x: 0.9)], at: 70)
        let still = try #require(stillEvent)
        expectNoDifference(still.velocity, .init(vector: .zero, measuredAt: .milliseconds(70)))
    }

    @Test func aLockedAxisOutlastsAReversal() throws {
        var recognizer = try TouchRecognizer.swiping()
        let reversedEvent = recognizer.receive([Touch(id: 1, x: 0.3, y: 0.9), Touch(id: 2, x: 0.5, y: 0.9), Touch(id: 3, x: 0.7, y: 0.9)], at: 100)
        let reversed = try #require(reversedEvent)
        expectNoDifference(reversed.axis, .horizontal)
    }

    // --- [CANDIDATES]

    @Test(arguments: [(0.15, false), (0.02, true)]) func aRotationAcrossTheHalfTurnTakesTheShortWay(threshold: Double, isRecognized: Bool) {
        var recognizer = TouchRecognizer.recognizing([.rotation]) { configuration in configuration.rotationThresholdRadians = threshold }
        let turned = { (degrees: Double) -> [Touch] in
            let (x, y) = (0.1 * cos(degrees * .pi / 180), 0.1 * sin(degrees * .pi / 180))
            return [Touch(id: 1, x: 0.5 - x, y: 0.5 - y), Touch(id: 2, x: 0.5 + x, y: 0.5 + y)]
        }
        _ = recognizer.receive(turned(179), at: 0)
        let rotation = recognizer.receive(turned(-179), at: 50)?.rotation
        #expect(rotation.map { angle in abs(angle - 2 * .pi / 180) < 1e-9 } == (isRecognized ? true : nil))
    }

    @Test func coincidentContactsSwipeWithoutAScaleOrAnAngle() throws {
        var recognizer = TouchRecognizer.recognizing()
        _ = recognizer.receive(pair(0.4, 0.4), at: 0)
        let swipeEvent = recognizer.receive(pair(0.6, 0.6), at: 50)
        let swipe = try #require(swipeEvent)
        expectNoDifference(swipe.gesture, .swipe)
        expectNoDifference([swipe.scale, swipe.rotation], [1, nil])
    }

    @Test func anEmptyOrderRecognizesNothing() {
        var recognizer = TouchRecognizer.recognizing([])
        expectNoDifference([recognizer.receive(landed, at: 0), recognizer.receive(travelled, at: 50)], [nil, nil])
    }

    @Test func aRefusedStartIsAskedOnceUntilTheGroupChanges() {
        var (recognizer, asked) = (TouchRecognizer.recognizing([.swipe]), [Int]())
        let groups: [[Touch]] = [pair(0.4, 0.6), pair(0.5, 0.7), pair(0.6, 0.8).reversed(), pair(0.6, 0.8) + [Touch(id: 3, x: 0.9)]]
        let events = groups.enumerated().map { position, touches -> TouchRecognizer.Event? in
            let frame = MultitouchDevice.Frame(deviceID: 1, contacts: touches.map(\.contact), timestamp: .milliseconds(position * 10), number: UInt64(position))
            return recognizer.process(
                frame,
                allowsStart: { contacts in
                    asked.append(contacts.count)
                    return false
                })
        }
        expectNoDifference(events, [nil, nil, nil, nil])
        expectNoDifference(asked, [2, 3])
    }

    @Test func aContactKeepsItsOriginAndWidestDriftUntilItDeparts() throws {
        var recognizer = TouchRecognizer.recognizing([])
        let second = MultitouchContact.Identity(pathID: 2, fingerID: 2)
        let frames: [(touches: [Touch], time: Int)] = [([Touch(id: 1, x: 0.4)], 0), (pair(0.4, 0.6), 100), (pair(0.44, 0.56), 150), (pair(0.4, 0.6), 200)]
        frames.forEach { touches, time in _ = recognizer.receive(touches, at: time) }
        let motion = try #require(recognizer.motion(of: second))
        expectNoDifference(motion.observedAt, .milliseconds(100))
        expectNoDifference(motion.first.position.x, 0.6)
        #expect(abs(motion.maximumDrift - 0.04) < 1e-9)
        _ = recognizer.receive([Touch(id: 1, x: 0.4)], at: 210)
        expectNoDifference(recognizer.motion(of: second)?.observedAt, nil)
        _ = recognizer.receive(pair(0.4, 0.7), at: 220)
        expectNoDifference(recognizer.motion(of: second)?.maximumDrift, 0)
    }

    @Test(arguments: excluded) private func anExcludedContactLeavesTheGroupUnchangedUntilItDeparts(palm: Touch) throws {
        var recognizer = TouchRecognizer.recognizing([.swipe])
        _ = recognizer.receive(pair(0.4, 0.6) + [palm], at: 0)
        expectNoDifference(recognizer.contacts.map(\.pathID), [1, 2])
        let inward = Touch(id: 9, x: 0.4, state: palm.state == .makeTouch ? .touching : palm.state, majorAxis: palm.majorAxis)
        let swipeEvent = recognizer.receive(pair(0.5, 0.7) + [inward], at: 50)
        let swipe = try #require(swipeEvent)
        expectNoDifference(swipe.fingerCount, 2)
    }

    // --- [ENDING]

    @Test func aGapLocksOutContactsAlreadyDownWhereAnIdleInterruptionDoesNot() throws {
        var recognizer = try TouchRecognizer.swiping()
        expectNoDifference(recognizer.cancel(.gap)?.transition, .cancelled(.gap))
        expectNoDifference([recognizer.receive(landed, at: 60), recognizer.receive(travelled, at: 70), recognizer.receive([], at: 80)], [nil, nil, nil])
        expectNoDifference(recognizer.cancel(), nil)
        expectNoDifference([recognizer.receive(landed, at: 90)?.transition, recognizer.receive(travelled, at: 100)?.transition], [nil, .began])
    }

    @Test func onlyAChangedPolicyCancels() throws {
        var recognizer = try TouchRecognizer.swiping()
        var configuration = recognizer.configuration
        configuration.recognitionOrder = [.swipe, .swipe]
        configuration.requiredStabilityFrames = 0
        expectNoDifference(recognizer.configure(configuration), nil)
        expectNoDifference(recognizer.receive(travelled, at: 55)?.transition, .changed)
        configuration.swipeThreshold = 0.2
        expectNoDifference(recognizer.configure(configuration)?.transition, .cancelled(.policyChanged))
    }

    @Test(arguments: endings) private func eachDepartureEndsTheGestureOnceUntilAllAreUp(touches: [Touch], transition: TouchRecognizer.Transition) throws {
        var recognizer = try TouchRecognizer.swiping()
        let endedEvent = recognizer.receive(touches, at: 60)
        let ended = try #require(endedEvent)
        expectNoDifference(ended.transition, transition)
        expectNoDifference(ended.fingerCount, 3)
        expectNoDifference(ended.releaseVelocity == nil, transition != .ended(.lifted))
        let survivors = touches.isEmpty ? [] : [recognizer.receive(landed, at: 70), recognizer.receive(travelled, at: 80)]
        expectNoDifference(survivors.compactMap(\.self), [])
        expectNoDifference([recognizer.receive([], at: 90), recognizer.receive(landed, at: 100)], [nil, nil])
        expectNoDifference(recognizer.receive(travelled, at: 150)?.transition, .began)
    }

    // --- [HANDS]

    @Test func everyFingerOfAHandCountsTowardItsRotation() throws {
        func hand(_ degrees: Double) -> [Touch] {
            [0.0, 120, 240].enumerated().map { index, start in
                let angle = (start + degrees) * .pi / 180
                return Touch(id: Int32(index + 1), x: 0.5 + 0.2 * cos(angle), y: 0.5 + 0.2 * sin(angle))
            }
        }
        var recognizer = TouchRecognizer.recognizing([.rotation])
        _ = recognizer.receive(hand(0), at: 0)
        let rotation = recognizer.receive(hand(-20), at: 50)
        let event = try #require(rotation)
        #expect(abs((event.rotation ?? 0) + 20 * .pi / 180) < 1e-9)
        expectNoDifference(event.direction, .clockwise)
    }

    @Test func eachEdgeExcludesByItsOwnMargin() {
        let land = { (x: Double, y: Double) in [Touch(id: 1, x: x, y: y, state: .makeTouch), Touch(id: 2, x: 0.5, state: .makeTouch)] }
        let counts = [(0.05, 0.5), (0.95, 0.5), (0.5, 0.05), (0.5, 0.95)].map { x, y in
            var recognizer = TouchRecognizer.recognizing { configuration in configuration.edgeMargins = .init(left: 0.1, bottom: 0.1) }
            _ = recognizer.receive(land(x, y), at: 0)
            return recognizer.contacts.count
        }
        expectNoDifference(counts, [1, 2, 1, 2])
    }
}
