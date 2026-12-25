internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct DragAndInputTests {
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

    @Test func aDragMovesTheWayOfItsPointerUntilItIsCanceled() throws {
        var drag = Drag(configuration: .init(minimumDistance: 0))
        _ = drag.receive(.began(location: CGPoint(x: 10, y: 10), timestamp: 1))
        let moved = drag.receive(.changed(location: CGPoint(x: 22, y: 10), timestamp: 1.1))
        let sample = try #require(moved?.sample)
        #expect(sample.velocity.dx > 0)
        #expect(sample.relativeVelocity(to: CGPoint(x: 10, y: 10), from: CGPoint(x: 0, y: 10)).dx > 0)
        #expect(sample.relativeVelocity(to: CGPoint(x: 0, y: 10), from: CGPoint(x: 10, y: 10)).dx < 0)
        _ = drag.receive(.cancelled)
        expectNoDifference(drag.velocity, .zero)
    }

    @Test @MainActor func capturedDragRejectsEarlierOrMismatchedReleasesAndUsesProjectedPoints() throws {
        let origin = CGPoint(x: 20, y: 20)
        func input(_ type: NSEvent.EventType, time: TimeInterval, projected: CGPoint?) throws -> Drag.Event? {
            let mouse = NSEvent.mouseEvent(with: type, location: origin, modifierFlags: .shift, timestamp: time, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
            return try Drag.Event(#require(mouse), for: .left, location: projected, since: 1, mouseNumber: nil)
        }
        var drag = Drag(configuration: .init(minimumDistance: 4))
        _ = drag.receive(.began(location: origin, timestamp: 1))
        let movement = try input(.leftMouseDragged, time: 1.1, projected: CGPoint(x: 35, y: 20))
        let moved = try #require(movement)
        expectNoDifference(drag.receive(moved)?.sample?.translation, CGSize(width: 15, height: 0))
        expectNoDifference(try input(.rightMouseUp, time: 1.2, projected: origin), nil)
        expectNoDifference(try input(.leftMouseUp, time: 0.8, projected: origin), nil)
        let release = try input(.leftMouseUp, time: 1.3, projected: CGPoint(x: 40, y: 20))
        let released = release.flatMap { drag.receive($0) }
        let ended = try #require(released)
        expectNoDifference(ended.phase, .ended)
        expectNoDifference(ended.sample?.delta, CGSize(width: 5, height: 0))
        expectNoDifference(ended.sample?.modifiers, .shift)
        expectNoDifference(try input(.leftMouseUp, time: 1.4, projected: nil), .cancelled)
    }

    @Test func pressureStageMachineTransitionsCleanlyAcrossStagesAndTermination() {
        let failedOnCancel = PressureStageMachine.transition(from: .possible, isCancelled: true, isEnded: false, stage: nil, minimumStage: 1)
        let ignoredBelowMinimum = PressureStageMachine.transition(from: .possible, isCancelled: false, isEnded: false, stage: 1, minimumStage: 2)
        let beganAtMinimum = PressureStageMachine.transition(from: .possible, isCancelled: false, isEnded: false, stage: 2, minimumStage: 2)
        let changedInFlight = PressureStageMachine.transition(from: .began, isCancelled: false, isEnded: false, stage: 2, minimumStage: 2)
        let endedAtZero = PressureStageMachine.transition(from: .changed, isCancelled: false, isEnded: false, stage: 0, minimumStage: 1)

        expectNoDifference(failedOnCancel, .failed)
        expectNoDifference(ignoredBelowMinimum, nil)
        expectNoDifference(beganAtMinimum, .began)
        expectNoDifference(changedInFlight, .changed)
        expectNoDifference(endedAtZero, .ended)
    }

    @Test func tabletSamplesAndProximityTrackerEnforceBoundsAndInkingDevices() {
        var tracker = TabletProximityTracker(acceptedDevices: [.pen, .unknown])
        #expect(tracker.isAllowed(.tablet(deviceID: 7)))

        let eraserEnter = TabletProximity(deviceID: 7, isEntering: true, tool: .init(deviceType: .eraser))
        let acceptedEraser = tracker.receive(eraserEnter)
        #expect(!acceptedEraser)
        #expect(!tracker.isAllowed(.tablet(deviceID: 7)))

        let eraserExit = TabletProximity(deviceID: 7, isEntering: false, tool: .init(deviceType: .eraser))
        let restoredAfterExit = tracker.receive(eraserExit)
        #expect(restoredAfterExit)
        #expect(tracker.isAllowed(.tablet(deviceID: 7)))

        let sample = TabletSample(
            source: .tablet(deviceID: 7), location: CGPoint(x: 100, y: 200), timestamp: 2.0, pressure: 1.5, tilt: CGPoint(x: 1, y: 0), azimuthVector: CGPoint(x: 0, y: -1), rotation: 12,
            tangentialPressure: -2.5)
        expectNoDifference(sample?.pressure, 1)
        expectNoDifference(sample?.tangentialPressure, -1)
        #expect(abs((sample?.azimuth ?? 0) - 1.5 * .pi) < 1e-6)
        let altitudeValue = sample?.altitude ?? 1
        #expect(abs(altitudeValue) < 1e-6)

        let mouse = TabletSample(source: .primaryMouse, location: CGPoint(x: 10, y: 20), timestamp: 1.0, pressure: 0.25)
        expectNoDifference(mouse?.pressure, 1)
        expectNoDifference(mouse?.azimuth, nil)

        expectNoDifference(TabletSample(source: .primaryMouse, location: CGPoint(x: CGFloat.nan, y: 0), timestamp: 0), nil)
    }

    @Test func trackpadTouchReducerTracksCentroidOriginAndRestingExclusions() {
        var reducer = TrackpadTouchReducer()
        let deviceSize = CGSize(width: 100, height: 80)

        let first = reducer.receive([
            TrackpadTouchInput(id: 1, normalizedPosition: CGPoint(x: 0.2, y: 0.5), deviceSize: deviceSize, deviceID: 10, isBegan: true),
            TrackpadTouchInput(id: 2, normalizedPosition: CGPoint(x: 0.9, y: 0.9), deviceSize: deviceSize, deviceID: 10, isResting: true)
        ])
        expectNoDifference(first?.contacts.count, 1)
        expectNoDifference(first?.centroid, CGPoint(x: 20, y: 40))
        expectNoDifference(first?.origin, CGPoint(x: 20, y: 40))

        let moved = reducer.receive([TrackpadTouchInput(id: 1, normalizedPosition: CGPoint(x: 0.5, y: 0.5), deviceSize: deviceSize, deviceID: 10)])
        expectNoDifference(moved?.origin, CGPoint(x: 20, y: 40))
        expectNoDifference(moved?.centroid, CGPoint(x: 50, y: 40))
        #expect(abs((moved?.centroidDisplacement ?? 0) - 30) < 1e-6)

        let ended = reducer.receive([TrackpadTouchInput(id: 1, normalizedPosition: CGPoint(x: 0.5, y: 0.5), deviceSize: deviceSize, deviceID: 10, isTouching: false, isEndedOrCancelled: true)])
        expectNoDifference(ended, nil)
        expectNoDifference(reducer.current, nil)
    }
}
