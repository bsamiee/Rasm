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

private func touch(_ id: Int, at x: CGFloat, y: CGFloat = 0.5, device: Int = 1, phase: TrackpadTouchInput.Phase = .active) -> TrackpadTouchInput {
    TrackpadTouchInput(id: id, normalizedPosition: CGPoint(x: x, y: y), deviceSize: CGSize(width: 100, height: 80), deviceID: device, phase: phase)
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

    @Test(arguments: [(0.1, 600), (0.2, 0)] as [(TimeInterval, CGFloat)]) func aLiftCountsItsLastTravelOnceAndForgetsItAfterAPause(time: TimeInterval, speed: CGFloat) {
        var drag = Drag(configuration: .init(minimumDistance: 0))
        _ = drag.receive(.began(location: .zero, timestamp: 0))
        _ = drag.receive(.changed(location: CGPoint(x: 10, y: 0), timestamp: 0.05))
        let lifted = drag.receive(.ended(location: CGPoint(x: 40, y: 0), timestamp: time))
        #expect(abs((lifted?.sample?.velocity.dx ?? .nan) - speed) < 1e-6)
    }

    @Test(arguments: [(11, true, nil, nil), (15, false, .active, .ended), (nil, false, nil, .cancelled)] as [(CGFloat?, Bool, Drag.Phase?, Drag.Phase?)])
    func aReleaseIsAClickUntilThePressHasTravelled(x: CGFloat?, isClick: Bool, change: Drag.Phase?, end: Drag.Phase?) {
        func contact(at x: CGFloat, _ timestamp: TimeInterval) -> Contact {
            Contact(start: CGPoint(x: 10, y: 10), location: CGPoint(x: x, y: 10), localLocation: .zero, velocity: .zero, timestamp: timestamp, duration: timestamp - 1, modifiers: [])
        }
        var drag = Drag(configuration: .init(minimumDistance: 2))
        let start = drag.receive(contact(at: 10, 1), ending: false)
        expectNoDifference(start, [.transition(.init(phase: .pending, sample: nil))])
        let released = drag.receive(x.map { x in contact(at: x, 1.05) }, ending: true)
        #expect(released.contains(.click) == isClick)
        let phases = released.compactMap { step -> Drag.Phase? in
            switch step {
            case .transition(let transition): transition.phase
            case .click: nil
            }
        }
        expectNoDifference(phases, [change, end].compactMap { $0 })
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

    // --- [CONTACT]

    @Test(
        arguments: [(2, [1, 2, 3, 1, 0], [.possible, .began, .changed, .changed, .ended]), (2, [1, 0], [.possible, .failed]), (1, [1, 0, 1], [.began, .ended, .ended])]
            as [(Int, [Int], [NSGestureRecognizer.State])]) func aFirmPressBeginsAtItsStageAndEndsOnceAtItsRelease(minimum: Int, stages: [Int], states: [NSGestureRecognizer.State])
    {
        let reached = stages.reductions(NSGestureRecognizer.State.possible) { state, stage in state.following(stage > 0 ? .dragged : .up, isMet: stage >= minimum) ?? state }
        #expect(Array(reached.dropFirst()) == states)
    }

    @Test(
        arguments: [
            (Contact.Rule(), false, 0), (Contact.Rule(stage: 2), true, 0), (Contact.Rule(stage: 2), false, 0.6), (Contact.Rule(stage: 2, duration: 1), false, 1),
            (Contact.Rule(stage: 2, pressureFallback: nil), false, nil), (Contact.Rule(duration: 0.5), true, 0.5)
        ] as [(Contact.Rule, Bool, TimeInterval?)]) func aMouseReachesAFirmPressByHoldingItsButton(rule: Contact.Rule, hasStages: Bool, delay: TimeInterval?)
    { #expect(rule.delay(hasStages: hasStages) == delay) }

    // --- [TABLET]

    @MainActor
    @Test(
        arguments: [
            ([(.eraser, true), (.eraser, false)], [.eraser, nil]), ([(.pen, true), (.eraser, true)], [.pen, .eraser]), ([(.pen, true), (.eraser, true), (.pen, false)], [.pen, .eraser, .eraser]),
            ([(.eraser, true), (.unknown, false)], [.eraser, nil])
        ] as [([(NSEvent.PointingDeviceType, Bool)], [NSEvent.PointingDeviceType?])]) func aToolIsNearUntilItLeavesOrAnotherTakesItsPlace(
            moves: [(NSEvent.PointingDeviceType, Bool)], near: [NSEvent.PointingDeviceType?]
        )
    {
        let tablet = Tablet()
        let tools = moves.map { type, isEntering in
            let tool = Tablet.Tool(deviceType: type)
            tablet.receive(isEntering ? .entering(tool) : .exiting(tool), of: 7)
            return tablet.tools[7]?.deviceType
        }
        #expect(tools == near)
    }

    @Test(arguments: [(.zero, nil, .pi / 2), (CGPoint(x: 0.5, y: 0), 0, .pi / 4), (CGPoint(x: 0, y: -1), .pi * 1.5, 0), (CGPoint(x: 0, y: 1), .pi / 2, 0)] as [(CGPoint, CGFloat?, CGFloat)])
    func aTiltedPenPointsAroundTheCircleAndDownToTheTablet(tilt: CGPoint, azimuth: CGFloat?, altitude: CGFloat) {
        let pen = Contact.Pen(device: 7, tilt: tilt)
        expectNoDifference(pen.azimuth, azimuth)
        expectNoDifference(pen.altitude, altitude)
    }

    // --- [TRACKPAD]

    @Test func cancellingTheTrackedDeviceEndsItsLastFrameOnce() throws {
        var reducer = TrackpadTouchReducer()
        reducer.receive([touch(1, at: 0.25, phase: .began)])
        let frame = try #require(reducer.current)
        #expect(reducer.receive([touch(2, at: 0.8, device: 2, phase: .cancelled)]).isEmpty)
        expectNoDifference(reducer.receive([touch(1, at: 0.25, phase: .cancelled)]), [.termination(.cancelled(frame))])
        #expect(reducer.cancel().isEmpty)
    }

    @Test(
        arguments: [
            ([[touch(1, at: 0.25, phase: .began), touch(2, at: 0.75, phase: .resting)], [touch(1, at: 0.5)]], [0, 25]),
            ([[touch(1, at: 0.25, phase: .began)], [touch(1, at: 0.5), touch(2, at: 0.75, phase: .began)]], [0, 0]),
            ([[touch(1, at: 0.25, phase: .began), touch(2, at: 0.75, phase: .began)], [touch(1, at: 0.5), touch(2, at: 0.75, phase: .ended)]], [0, 0]),
            ([[touch(1, at: 0.25, phase: .began)], [touch(1, at: 0.75, device: 2, phase: .began)], [touch(1, at: 0.5)]], [0, 0, 25]),
            ([[touch(1, at: 0.25, phase: .began)], [touch(1, at: 0.5, phase: .ended)]], [0, nil]), ([[touch(1, at: 0.25)]], [nil])
        ] as [([[TrackpadTouchInput]], [CGFloat?])]) func aSwipeIsMeasuredFromWhereItsFingersLanded(events: [[TrackpadTouchInput]], displacements: [CGFloat?])
    {
        let frames = events.reductions(into: TrackpadTouchReducer()) { reducer, touches in reducer.receive(touches) }
        expectNoDifference(frames.dropFirst().map { reducer in reducer.current?.centroidDisplacement }, displacements)
    }

    @Test func theCenterOfTheFingersIsInTheSizeOfTheTrackpad() {
        let frame = TrackpadTouchReducer().evaluating([touch(1, at: 0.25, phase: .began), touch(2, at: 0.75, y: 1, phase: .began)])
        expectNoDifference(frame?.centroid, CGPoint(x: 50, y: 60))
    }
}
