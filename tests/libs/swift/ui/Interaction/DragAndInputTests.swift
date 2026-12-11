internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Interaction
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct DragAndInputTests {
    @Test
    func dragStateMachineRespectsThresholdAxisLockVelocityAndCancellation() {
        var drag = Drag(configuration: .init(minimumDistance: 6, axisLock: .dominant(minimumDistance: 4)))

        let began = drag.receive(.began(location: CGPoint(x: 10, y: 10), timestamp: 1.0, modifiers: [.shift]))
        expectNoDifference(began?.phase, .pending)
        expectNoDifference(drag.phase, .pending)

        let subthreshold = drag.receive(.changed(location: CGPoint(x: 13, y: 12), timestamp: 1.05, modifiers: [.shift]))
        expectNoDifference(subthreshold, nil)
        expectNoDifference(drag.phase, .pending)

        let crossed = drag.receive(.changed(location: CGPoint(x: 22, y: 12), timestamp: 1.1, modifiers: [.shift]))
        expectNoDifference(crossed?.phase, .active)
        expectNoDifference(drag.lockedAxis, .horizontal)
        expectNoDifference(crossed?.sample?.translation, CGSize(width: 12, height: 0))
        expectNoDifference(crossed?.sample?.location, CGPoint(x: 22, y: 10))
        let positiveXVelocity = (crossed?.sample?.velocity.dx ?? 0) > 0
        #expect(positiveXVelocity)

        let relative = crossed?.sample?.relativeVelocity(to: CGPoint(x: 10, y: 10), from: CGPoint(x: 0, y: 10))
        let positiveRelativeVelocity = (relative?.dx ?? 0) > 0
        #expect(positiveRelativeVelocity)

        let cancelled = drag.receive(.cancelled)
        expectNoDifference(cancelled?.phase, .cancelled)
        expectNoDifference(drag.phase, .cancelled)

        var pendingEnd = Drag(configuration: .init(minimumDistance: 10))
        _ = pendingEnd.receive(.began(location: .zero, timestamp: 0))
        let endedBeforeThreshold = pendingEnd.receive(.ended(location: CGPoint(x: 2, y: 2), timestamp: 0.1))
        expectNoDifference(endedBeforeThreshold?.phase, .cancelled)
        expectNoDifference(pendingEnd.phase, .cancelled)

        var immediate = Drag(configuration: .init(minimumDistance: 0, axisLock: .vertical))
        let immediateBegan = immediate.receive(.began(location: .zero, timestamp: 0))
        expectNoDifference(immediateBegan?.phase, .active)
        let movedVertical = immediate.receive(.changed(location: CGPoint(x: 50, y: -30), timestamp: 0.1))
        expectNoDifference(movedVertical?.sample?.translation, CGSize(width: 0, height: -30))
        let ended = immediate.receive(.ended(location: CGPoint(x: 50, y: -30), timestamp: 0.2))
        expectNoDifference(ended?.phase, .ended)
    }

    @Test
    @MainActor
    func dragSessionTracksViewLocalEventsRejectsMismatchedButtonsAndCancels() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false,
        )
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        window.contentView = view

        let session = Drag.Session(configuration: .init(minimumDistance: 4, button: .left))
        var recorded: [(Drag.Phase, Drag.Session.ReleaseReason?)] = []

        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1,
        )
        let down = try #require(downEvent)
        #expect(
            session.begin(with: down, in: view, coordinateMode: .viewLocal) { transition, reason in
                recorded.append((transition.phase, reason))
            }
        )
        #expect(session.isActive)

        let draggedEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 35, y: 20),
            modifierFlags: [],
            timestamp: 1.1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1,
        )
        let dragged = try #require(draggedEvent)
        #expect(session.update(with: dragged))

        let wrongButtonUpEvent = NSEvent.mouseEvent(
            with: .rightMouseUp,
            location: NSPoint(x: 35, y: 20),
            modifierFlags: [],
            timestamp: 1.15,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0,
        )
        let wrongButtonUp = try #require(wrongButtonUpEvent)
        #expect(!session.end(with: wrongButtonUp))
        #expect(session.isActive)

        let rightButtonUpEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 40, y: 20),
            modifierFlags: [],
            timestamp: 1.2,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0,
        )
        let rightButtonUp = try #require(rightButtonUpEvent)
        #expect(session.end(with: rightButtonUp))
        #expect(!session.isActive)
        expectNoDifference(recorded.map(\.0), [.pending, .active, .ended])
        expectNoDifference(recorded.last?.1, .ended)

        session.cancel(reason: .escapeKey)
        expectNoDifference(recorded.count, 3)
    }

    @Test
    func pressureStageMachineTransitionsCleanlyAcrossStagesAndTermination() {
        let failedOnCancel = PressureStageMachine.transition(
            from: .possible,
            isCancelled: true,
            isEnded: false,
            stage: nil,
            minimumStage: 1,
        )
        let ignoredBelowMinimum = PressureStageMachine.transition(
            from: .possible,
            isCancelled: false,
            isEnded: false,
            stage: 1,
            minimumStage: 2,
        )
        let beganAtMinimum = PressureStageMachine.transition(
            from: .possible,
            isCancelled: false,
            isEnded: false,
            stage: 2,
            minimumStage: 2,
        )
        let changedInFlight = PressureStageMachine.transition(
            from: .began,
            isCancelled: false,
            isEnded: false,
            stage: 2,
            minimumStage: 2,
        )
        let endedAtZero = PressureStageMachine.transition(
            from: .changed,
            isCancelled: false,
            isEnded: false,
            stage: 0,
            minimumStage: 1,
        )

        expectNoDifference(failedOnCancel, .failed)
        expectNoDifference(ignoredBelowMinimum, nil)
        expectNoDifference(beganAtMinimum, .began)
        expectNoDifference(changedInFlight, .changed)
        expectNoDifference(endedAtZero, .ended)
    }

    @Test
    func tabletSamplesAndProximityTrackerEnforceBoundsAndInkingDevices() {
        var tracker = TabletProximityTracker()
        #expect(tracker.isAllowed(.tablet(deviceID: 7)))

        let eraserEnter = TabletProximity(deviceID: 7, isEntering: true, deviceType: .eraser)
        let acceptedEraser = tracker.receive(eraserEnter)
        #expect(!acceptedEraser)
        #expect(!tracker.isAllowed(.tablet(deviceID: 7)))

        let eraserExit = TabletProximity(deviceID: 7, isEntering: false, deviceType: .eraser)
        let restoredAfterExit = tracker.receive(eraserExit)
        #expect(restoredAfterExit)
        #expect(tracker.isAllowed(.tablet(deviceID: 7)))

        let sample = TabletSample(
            source: .tablet(deviceID: 7),
            location: CGPoint(x: 100, y: 200),
            timestamp: 2.0,
            pressure: 1.5,
            tilt: CGPoint(x: 1, y: 0),
            azimuthVector: CGPoint(x: 0, y: -1),
            rotation: 12,
            tangentialPressure: -2.5,
        )
        expectNoDifference(sample?.pressure, 1)
        expectNoDifference(sample?.tangentialPressure, -1)
        let wrappedAzimuth = abs((sample?.azimuth ?? 0) - 1.5 * .pi) < 1e-6
        let altitudeValue = sample?.altitude ?? 1
        let flatAltitude = abs(altitudeValue) < 1e-6
        #expect(wrappedAzimuth)
        #expect(flatAltitude)

        let mouse = TabletSample(
            source: .primaryMouse,
            location: CGPoint(x: 10, y: 20),
            timestamp: 1.0,
            pressure: 0.25,
        )
        expectNoDifference(mouse?.pressure, 1)
        expectNoDifference(mouse?.azimuth, nil)

        expectNoDifference(
            TabletSample(
                source: .primaryMouse,
                location: CGPoint(x: CGFloat.nan, y: 0),
                timestamp: 0,
            ),
            nil,
        )
    }

    @Test
    func trackpadTouchReducerTracksCentroidOriginAndRestingExclusions() {
        var reducer = TrackpadTouchReducer()
        let deviceSize = CGSize(width: 100, height: 80)

        let first = reducer.receive([
            TrackpadTouchInput(
                id: 1,
                normalizedPosition: CGPoint(x: 0.2, y: 0.5),
                deviceSize: deviceSize,
                deviceID: 10,
                isBegan: true,
            ),
            TrackpadTouchInput(
                id: 2,
                normalizedPosition: CGPoint(x: 0.9, y: 0.9),
                deviceSize: deviceSize,
                deviceID: 10,
                isResting: true,
            ),
        ])
        expectNoDifference(first?.contacts.count, 1)
        expectNoDifference(first?.centroid, CGPoint(x: 20, y: 40))
        expectNoDifference(first?.origin, CGPoint(x: 20, y: 40))

        let moved = reducer.receive([
            TrackpadTouchInput(
                id: 1,
                normalizedPosition: CGPoint(x: 0.5, y: 0.5),
                deviceSize: deviceSize,
                deviceID: 10,
            )
        ])
        expectNoDifference(moved?.origin, CGPoint(x: 20, y: 40))
        expectNoDifference(moved?.centroid, CGPoint(x: 50, y: 40))
        let displacedThirty = abs((moved?.centroidDisplacement ?? 0) - 30) < 1e-6
        #expect(displacedThirty)

        let ended = reducer.receive([
            TrackpadTouchInput(
                id: 1,
                normalizedPosition: CGPoint(x: 0.5, y: 0.5),
                deviceSize: deviceSize,
                deviceID: 10,
                isTouching: false,
                isEndedOrCancelled: true,
            )
        ])
        expectNoDifference(ended, nil)
        expectNoDifference(reducer.current, nil)
    }

    @Test
    func arrangementNormalizationAndSnapCoordinateTranslation() {
        let item = WindowArrangementItem(
            id: 7,
            title: "Editor",
            frame: CGRect(x: 200, y: 100, width: 400, height: 300),
        )
        let norm = item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600))
        let normMinXMatches = abs(norm.minX - 0.25) < 0.001
        let normWidthMatches = abs(norm.width - 0.5) < 0.001
        #expect(normMinXMatches)
        #expect(normWidthMatches)

        let moved = WindowSnapCoordinateMath.appKitOrigin(
            initialOrigin: CGPoint(x: 100, y: 500),
            quartzTranslation: CGSize(width: 40, height: -25),
        )
        let originMatches = moved == CGPoint(x: 140, y: 525)
        #expect(originMatches)
    }
}
