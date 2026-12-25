internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private func touch(_ id: Int, at x: CGFloat, y: CGFloat = 0.5, device: Int = 1, isBegan: Bool = false, isResting: Bool = false, isEnded: Bool = false) -> TrackpadTouchInput {
    TrackpadTouchInput(
        id: id, normalizedPosition: CGPoint(x: x, y: y), deviceSize: CGSize(width: 100, height: 80), deviceID: device, isBegan: isBegan, isTouching: !isEnded, isResting: isResting,
        isEndedOrCancelled: isEnded)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DragAndInputTests {
    // --- [DRAG]

    @Test(
        arguments: [
            (
                6,
                [
                    .began(location: CGPoint(x: 10, y: 10), timestamp: 1), .changed(location: CGPoint(x: 13, y: 12), timestamp: 1.1), .changed(location: CGPoint(x: 22, y: 12), timestamp: 1.2),
                    .cancelled
                ], [.pending, .pending, .active, .cancelled]
            ), (10, [.began(location: .zero, timestamp: 0), .ended(location: CGPoint(x: 2, y: 2), timestamp: 0.1)], [.pending, .cancelled]),
            (0, [.began(location: .zero, timestamp: 0), .changed(location: CGPoint(x: 1, y: 0), timestamp: 0.1), .ended(location: CGPoint(x: 2, y: 0), timestamp: 0.2)], [.active, .active, .ended])
        ] as [(CGFloat, [Drag.Event], [Drag.Phase])]) func aPressIsADragFromItsMinimumDistance(distance: CGFloat, events: [Drag.Event], phases: [Drag.Phase])
    {
        let drags = events.reductions(Drag(configuration: .init(minimumDistance: distance))) { drag, event in drag.evaluating(event).next }
        expectNoDifference(drags.dropFirst().map(\.phase), phases)
    }

    @Test(
        arguments: [
            (.free, CGSize(width: 12, height: 50)), (.horizontal, CGSize(width: 12, height: 0)), (.vertical, CGSize(width: 0, height: 50)),
            (.dominant(minimumDistance: 4), CGSize(width: 12, height: 0))
        ] as [(Drag.AxisLock, CGSize)]) func aLockedDragStaysOnTheAxisItBeganOn(lock: Drag.AxisLock, translation: CGSize)
    {
        var drag = Drag(configuration: .init(minimumDistance: 6, axisLock: lock))
        _ = drag.receive(.began(location: CGPoint(x: 10, y: 10), timestamp: 1))
        _ = drag.receive(.changed(location: CGPoint(x: 22, y: 12), timestamp: 1.1))
        let sample = drag.receive(.changed(location: CGPoint(x: 22, y: 60), timestamp: 1.2))?.sample
        expectNoDifference(sample?.translation, translation)
        expectNoDifference(sample?.location, CGPoint(x: 10 + translation.width, y: 10 + translation.height))
    }

    @Test func theStepsOfADragAddUpToItsTranslation() async {
        await propertyCheck(
            input: Gen.int(in: -20...20).array(of: 3...12), Gen.int(in: 0...30), Gen.int(in: 0...3),
            perform: { places, distance, lock in
                let locks: [Drag.AxisLock] = [.free, .horizontal, .vertical, .dominant(minimumDistance: 4)]
                let points = places.adjacentPairs().map { x, y in CGPoint(x: x, y: y) }
                let moves = points.dropLast().enumerated().map { index, point in Drag.Event.changed(location: point, timestamp: Double(index)) }
                let release = points.suffix(1).map { point in Drag.Event.ended(location: point, timestamp: Double(points.count)) }
                var drag = Drag(configuration: .init(minimumDistance: CGFloat(distance), axisLock: locks[lock]))
                _ = drag.receive(.began(location: .zero, timestamp: 0))
                let samples = (moves + release).compactMap { event in drag.receive(event)?.sample }
                let sums = samples.reductions(CGSize.zero) { sum, sample in CGSize(width: sum.width + sample.delta.width, height: sum.height + sample.delta.height) }
                expectNoDifference(Array(sums.dropFirst()), samples.map(\.translation))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aDragHandsItsSpeedToTheAnimationThatFollowsUnlessItIsCanceled() {
        var drag = Drag(configuration: .init(minimumDistance: 0))
        _ = drag.receive(.began(location: .zero, timestamp: 0))
        let moved = drag.receive(.changed(location: CGPoint(x: 8, y: 4), timestamp: 0.1, velocity: CGVector(dx: 120, dy: -60)))
        expectNoDifference(moved?.sample?.relativeVelocity(to: CGPoint(x: 20, y: 0), from: CGPoint(x: 8, y: 4)), CGVector(dx: 10, dy: 15))
        _ = drag.receive(.cancelled)
        expectNoDifference(drag.velocity, .zero)
    }

    @MainActor
    @Test(
        arguments: [
            (.leftMouseDragged, 1.5, CGPoint(x: 35, y: 20), .changed(location: CGPoint(x: 35, y: 20), timestamp: 1.5, modifiers: .shift)),
            (.leftMouseUp, 1, CGPoint(x: 40, y: 20), .ended(location: CGPoint(x: 40, y: 20), timestamp: 1, modifiers: .shift)), (.leftMouseUp, 1.5, nil, .cancelled),
            (.leftMouseDragged, 1.5, nil, nil), (.leftMouseUp, 0.5, .zero, nil), (.rightMouseUp, 1.5, .zero, nil)
        ] as [(NSEvent.EventType, TimeInterval, CGPoint?, Drag.Event?)]) func aDragFollowsTheButtonThatBeganItFromItsPressOn(
            type: NSEvent.EventType, timestamp: TimeInterval, location: CGPoint?, expected: Drag.Event?
        ) throws
    {
        let event = NSEvent.mouseEvent(
            with: type, location: CGPoint(x: 5, y: 5), modifierFlags: .shift, timestamp: timestamp, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        let mouse = try #require(event)
        expectNoDifference(Drag.Event(mouse, for: .left, location: location, since: 1, mouseNumber: nil), expected)
    }

    // --- [PRESSURE]

    @Test(
        arguments: [
            (2, [1, 2, 3, 1], .ended, [.possible, .began, .changed, .changed, .ended]), (2, [1], .ended, [.possible, .failed]), (2, [1], .cancelled, [.possible, .failed]),
            (2, [2], .cancelled, [.began, .cancelled]), (1, [1, 0, 1], .cancelled, [.began, .ended, .ended, .ended])
        ] as [(Int, [Int], NSEvent.Phase, [PressureStageMachine.Phase])]) func aForcePressBeginsAtItsStageAndEndsOnce(
            minimum: Int, stages: [Int], finish: NSEvent.Phase, phases: [PressureStageMachine.Phase]
        )
    {
        let events = stages.map { stage in (phase: NSEvent.Phase.changed, stage: Int?.some(stage)) } + [(phase: finish, stage: nil)]
        let states = events.reductions(PressureStageMachine.Phase.possible) { state, event in
            PressureStageMachine.transition(from: state, isCancelled: event.phase == .cancelled, isEnded: event.phase == .ended, stage: event.stage, minimumStage: minimum) ?? state
        }
        expectNoDifference(Array(states.dropFirst()), phases)
    }

    // --- [TABLET]

    @Test(
        arguments: [
            ([(.eraser, true, 1), (.eraser, false, 2)], [false, true]), ([(.eraser, true, 1), (.pen, true, 2)], [false, true]), ([(.eraser, true, 2), (.eraser, false, 1)], [false, false]),
            ([(.eraser, true, 1), (.pen, false, 2)], [false, false])
        ] as [([(TabletPointingDevice, Bool, TimeInterval)], [Bool])]) func aToolThatIsNotAcceptedIsRefusedUntilItLeaves(moves: [(TabletPointingDevice, Bool, TimeInterval)], allowed: [Bool])
    {
        let trackers = moves.reductions(into: TabletProximityTracker(acceptedDevices: [.pen, .unknown])) { tracker, move in
            tracker.receive(TabletProximity(deviceID: 7, isEntering: move.1, tool: .init(deviceType: move.0), timestamp: move.2))
        }
        expectNoDifference(trackers.map { tracker in tracker.isAllowed(.tablet(deviceID: 7)) }, [true] + allowed)
    }

    @Test(arguments: [(-0.5, 2, 0, 1), (0.25, -0.5, 0.25, -0.5), (1.5, -2.5, 1, -1)] as [(CGFloat, CGFloat, CGFloat, CGFloat)]) func thePressureOfAPenStaysInItsRange(
        pressure: CGFloat, tangential: CGFloat, expectedPressure: CGFloat, expectedTangential: CGFloat
    ) {
        let sample = TabletSample(source: .tablet(deviceID: 7), location: .zero, timestamp: 0, pressure: pressure, tangentialPressure: tangential)
        expectNoDifference(sample?.pressure, expectedPressure)
        expectNoDifference(sample?.tangentialPressure, expectedTangential)
    }

    @Test(
        arguments: [
            (.zero, .zero, nil, CGFloat.pi / 2), (CGPoint(x: 0.5, y: 0), CGPoint(x: 1, y: 0), 0, CGFloat.pi / 4), (CGPoint(x: 0, y: 1), CGPoint(x: 0, y: -1), CGFloat.pi * 1.5, 0),
            (CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1), CGFloat.pi / 2, 0)
        ] as [(CGPoint, CGPoint, CGFloat?, CGFloat)]) func aTiltedPenPointsAroundTheCircleAndDownToTheTablet(tilt: CGPoint, vector: CGPoint, azimuth: CGFloat?, altitude: CGFloat)
    {
        let sample = TabletSample(source: .tablet(deviceID: 7), location: .zero, timestamp: 0, tilt: tilt, azimuthVector: vector)
        expectNoDifference(sample?.azimuth, azimuth)
        expectNoDifference(sample?.altitude, altitude)
    }

    @Test func aMouseDrawsAsAnUprightPenPressedInFull() {
        let point = CGPoint(x: 10, y: 20)
        let mouse = TabletSample(
            source: .primaryMouse, location: point, timestamp: 1, pressure: 0.25, tilt: CGPoint(x: 1, y: 0), azimuthVector: CGPoint(x: 1, y: 0), rotation: 12, tangentialPressure: 0.5)
        expectNoDifference(mouse, TabletSample(source: .primaryMouse, location: point, timestamp: 1))
        expectNoDifference(mouse?.pressure, 1)
    }

    @Test(arguments: [(CGPoint(x: CGFloat.nan, y: 0), 0, 1), (.zero, -1, 1), (.zero, .infinity, 1), (.zero, 0, .nan)] as [(CGPoint, TimeInterval, CGFloat)])
    func aSampleWithoutAPlaceATimeOrAPressureIsNone(location: CGPoint, timestamp: TimeInterval, pressure: CGFloat) {
        expectNoDifference(TabletSample(source: .tablet(deviceID: 7), location: location, timestamp: timestamp, pressure: pressure), nil)
    }

    // --- [TRACKPAD]

    @Test(
        arguments: [
            ([[touch(1, at: 0.25, isBegan: true), touch(2, at: 0.75, isResting: true)], [touch(1, at: 0.5)]], [0, 25]),
            ([[touch(1, at: 0.25, isBegan: true)], [touch(1, at: 0.5), touch(2, at: 0.75, isBegan: true)]], [0, 0]),
            ([[touch(1, at: 0.25, isBegan: true), touch(2, at: 0.75, isBegan: true)], [touch(1, at: 0.5), touch(2, at: 0.75, isEnded: true)]], [0, 0]),
            ([[touch(1, at: 0.25, isBegan: true)], [touch(1, at: 0.75, device: 2, isBegan: true)], [touch(1, at: 0.5)]], [0, 0, 25]),
            ([[touch(1, at: 0.25, isBegan: true)], [touch(1, at: 0.5, isEnded: true)]], [0, nil]), ([[touch(1, at: 0.25)]], [nil])
        ] as [([[TrackpadTouchInput]], [CGFloat?])]) func aSwipeIsMeasuredFromWhereItsFingersLanded(events: [[TrackpadTouchInput]], displacements: [CGFloat?])
    {
        let frames = events.reductions(into: TrackpadTouchReducer()) { reducer, touches in reducer.receive(touches) }
        expectNoDifference(frames.dropFirst().map { reducer in reducer.current?.centroidDisplacement }, displacements)
    }

    @Test func theCenterOfTheFingersIsInTheSizeOfTheTrackpad() {
        let frame = TrackpadTouchReducer().evaluating([touch(1, at: 0.25, isBegan: true), touch(2, at: 0.75, y: 1, isBegan: true)])
        expectNoDifference(frame?.centroid, CGPoint(x: 50, y: 60))
    }
}
