import AppKit
import CoreGraphics
import CustomDump
import Pointer
import SwiftUI
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct HoverAndRestTests {
    @Test
    func restSuppressesJitterWithinThresholdAndReleasesBeyondIt() {
        var rest = Rest(threshold: 3)
        #expect(!rest.isSuppressed)
        let initialAccepted = rest.accepts(CGPoint(x: 10, y: 10))
        #expect(initialAccepted)

        rest.suppress(at: CGPoint(x: 10, y: 10))
        #expect(rest.isSuppressed)

        let microMove = rest.evaluating(CGPoint(x: 12, y: 11))
        #expect(!microMove.accepted)
        #expect(microMove.next.isSuppressed)

        let edgeMove = rest.evaluating(CGPoint(x: 13, y: 10))
        #expect(!edgeMove.accepted)
        #expect(edgeMove.next.isSuppressed)

        let escapeMove = rest.evaluating(CGPoint(x: 13.5, y: 10))
        #expect(escapeMove.accepted)
        #expect(!escapeMove.next.isSuppressed)

        let rejectedInside = !rest.accepts(CGPoint(x: 11, y: 10))
        let acceptedOutside = rest.accepts(CGPoint(x: 14, y: 10))
        #expect(rejectedInside)
        #expect(acceptedOutside)
        #expect(!rest.isSuppressed)

        rest.suppress(at: CGPoint(x: CGFloat.nan, y: 0))
        #expect(!rest.isSuppressed)

        rest.suppress(at: CGPoint(x: 1, y: 1))
        rest.reset()
        #expect(!rest.isSuppressed)
    }

    @Test
    func hoverIntentSchedulesAsymmetricDwellAndCancelsOnReentryOrRevocation() {
        let dwell = HoverDwell.asymmetric
        var state = HoverIntentState(isAllowed: true)

        let entered = state.next(on: .pointerChanged(inside: true), dwell: dwell)
        expectNoDifference(entered.admittedChanged, nil)
        expectNoDifference(entered.scheduleDelay, .milliseconds(90))
        expectNoDifference(entered.state.pendingTarget, true)

        state = entered.state
        let admitted = state.next(on: .dwellCompleted(target: true), dwell: dwell)
        expectNoDifference(admitted.admittedChanged, true)
        expectNoDifference(admitted.scheduleDelay, nil)
        #expect(admitted.state.isAdmitted)

        state = admitted.state
        let exited = state.next(on: .pointerChanged(inside: false), dwell: dwell)
        expectNoDifference(exited.admittedChanged, nil)
        expectNoDifference(exited.scheduleDelay, .milliseconds(220))
        expectNoDifference(exited.state.pendingTarget, false)

        state = exited.state
        let reentered = state.next(on: .pointerChanged(inside: true), dwell: dwell)
        expectNoDifference(reentered.admittedChanged, nil)
        expectNoDifference(reentered.scheduleDelay, nil)
        #expect(reentered.state.isAdmitted)
        expectNoDifference(reentered.state.pendingTarget, nil)

        state = reentered.state
        let revoked = state.next(on: .eligibilityChanged(allowed: false), dwell: dwell)
        expectNoDifference(revoked.admittedChanged, false)
        #expect(!revoked.state.isAdmitted)
        #expect(!revoked.state.isAllowed)

        let immediate = HoverIntentState(isAllowed: true).next(
            on: .pointerChanged(inside: true),
            dwell: .immediate,
        )
        expectNoDifference(immediate.admittedChanged, true)
        expectNoDifference(immediate.scheduleDelay, nil)
    }

    @Test
    @MainActor
    func cursorStyleCoversAllStandardStylesAndAppKitEquivalents() {
        let cases: [CursorStyle] = [
            .default,
            .horizontalText,
            .verticalText,
            .rectSelection,
            .grabIdle,
            .grabActive,
            .link,
            .zoomIn,
            .zoomOut,
            .columnResize(directions: .all),
            .rowResize(directions: .all),
            .frameResize(position: .topTrailing, directions: .all),
            .image(Image(systemName: "plus"), hotSpot: .center),
        ]

        let missingCursors = cases.dropLast().filter { style in style.appKitCursor == nil }
        expectNoDifference(missingCursors, [])
        let imageCursorMissing = CursorStyle.image(Image(systemName: "plus")).appKitCursor == nil
        #expect(imageCursorMissing)
        #expect(CursorStyle.default.appKitCursor === NSCursor.arrow)
        #expect(CursorStyle.link.appKitCursor === NSCursor.pointingHand)
        #expect(CursorStyle.grabIdle.appKitCursor === NSCursor.openHand)
        #expect(CursorStyle.grabActive.appKitCursor === NSCursor.closedHand)
        expectNoDifference(cases.map(\.swiftUIStyle).count, cases.count)
        expectNoDifference(EnvironmentValues().cursorStyle, nil)
    }

    @Test
    @MainActor
    func trackingHoverOptionsViewAndSampleEmitExpectedPhases() throws {
        let options: TrackingHoverOptions = [.activeInKeyWindow, .inVisibleRect, .assumeInside]
        let appKit = options.appKitOptions
        #expect(appKit.contains(.activeInKeyWindow))
        #expect(appKit.contains(.inVisibleRect))
        #expect(appKit.contains(.assumeInside))
        #expect(appKit.contains(.mouseEnteredAndExited))
        #expect(appKit.contains(.mouseMoved))

        var samples: [TrackingHoverSample] = []
        let view = TrackingHoverView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), options: options) { sample in
            samples.append(sample)
        }
        #expect(view.isFlipped)
        let hitTestIgnored = view.hitTest(NSPoint(x: 10, y: 10)) == nil
        #expect(hitTestIgnored)

        let rawMoveEvent = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: NSPoint(x: 12, y: 24),
            modifierFlags: [.option],
            timestamp: 1.0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0,
        )
        let moveEvent = try #require(rawMoveEvent)
        view.mouseEntered(with: moveEvent)
        view.mouseEntered(with: moveEvent)
        view.mouseMoved(with: moveEvent)
        view.isTrackingEnabled = false
        view.resetTracking()

        expectNoDifference(
            samples,
            [
                TrackingHoverSample(phase: .entered(CGPoint(x: 12, y: 76)), modifiers: [.option]),
                TrackingHoverSample(phase: .moved(CGPoint(x: 12, y: 76)), modifiers: [.option]),
                TrackingHoverSample(phase: .moved(CGPoint(x: 12, y: 76)), modifiers: [.option]),
                TrackingHoverSample(phase: .exited, modifiers: []),
            ],
        )
        #expect(!view.isInside)
    }
}
