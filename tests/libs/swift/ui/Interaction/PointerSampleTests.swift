internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Motion
internal import Interaction
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct PointerSampleTests {
    @Test
    func velocityFilterSmoothsResetsAcrossGapsAndRejectsNonFiniteInputs() {
        var filter = PointerVelocityFilter(maximumSampleGap: 0.25, smoothing: 0.5)

        let first = filter.sample(location: CGPoint(x: 10, y: 20), timestamp: 1.0)
        expectNoDifference(first, .zero)

        let second = filter.sample(location: CGPoint(x: 20, y: 40), timestamp: 1.125)
        expectNoDifference(second, CGVector(dx: 40, dy: 80))

        let third = filter.sample(location: CGPoint(x: 30, y: 60), timestamp: 1.25)
        expectNoDifference(third, CGVector(dx: 60, dy: 120))

        let afterGap = filter.sample(location: CGPoint(x: 40, y: 60), timestamp: 1.625)
        expectNoDifference(afterGap, .zero)

        _ = filter.sample(location: CGPoint(x: 50, y: 80), timestamp: 1.75)
        let nonPositiveStep = filter.sample(location: CGPoint(x: 60, y: 90), timestamp: 1.75)
        expectNoDifference(nonPositiveStep, .zero)

        _ = filter.sample(location: CGPoint(x: 70, y: 110), timestamp: 1.875)
        let invalid = filter.sample(location: CGPoint(x: CGFloat.nan, y: 10), timestamp: 2.0)
        expectNoDifference(invalid, .zero)
        expectNoDifference(filter.velocity, .zero)

        filter.reset()
        expectNoDifference(filter.velocity, .zero)
    }

    @Test
    func pointerSampleSanitizesNonFiniteCoordinatesAndNormalizesInteraction() {
        let sanitized = PointerSample(
            location: CGPoint(x: CGFloat.infinity, y: 12),
            velocity: CGVector(dx: CGFloat.nan, dy: -40),
            modifiers: [.shift],
            pressedButtons: .left,
            isInside: true,
        )
        expectNoDifference(sanitized.location, CGPoint(x: 0, y: 12))
        expectNoDifference(sanitized.velocity, CGVector(dx: 0, dy: -40))

        let pressed = PointerSample(
            location: CGPoint(x: 50, y: 25),
            velocity: CGVector(dx: 200, dy: -100),
            pressedButtons: .left,
            isInside: false,
        ).surfaceInteraction(in: CGSize(width: 200, height: 100))
        expectNoDifference(pressed.phase, .pressed)
        expectNoDifference(pressed.normalizedLocation, CGPoint(x: 0.25, y: 0.25))
        expectNoDifference(pressed.velocity, CGVector(dx: 200, dy: -100))

        let hovered = PointerSample(
            location: CGPoint(x: 100, y: 50),
            isInside: true,
        ).surfaceInteraction(in: CGSize(width: 200, height: 100))
        expectNoDifference(hovered.phase, .hovered)

        let overridden = PointerSample(isInside: true).surfaceInteraction(
            in: CGSize(width: 0, height: 100),
            phase: .idle,
        )
        expectNoDifference(overridden.phase, .idle)
        expectNoDifference(overridden.normalizedLocation, CGPoint(x: 0.5, y: 0.5))
    }

    @Test
    func appKitModifierFlagsMapExpectedSwiftUIModifiers() {
        let flags: NSEvent.ModifierFlags = [.capsLock, .shift, .control, .option, .command, .numericPad]
        let mapped = EventModifiers(appKitFlags: flags)
        expectNoDifference(mapped, [.capsLock, .shift, .control, .option, .command, .numericPad])
        expectNoDifference(EventModifiers(appKitFlags: []), [])
    }

    @Test
    func mouseButtonBoundsMasksAndAppKitPressedBitmaskWork() {
        expectNoDifference(MouseButton(rawValue: -1), nil)
        expectNoDifference(MouseButton(rawValue: Int.bitWidth), nil)

        expectNoDifference(MouseButton.left, MouseButton(CGMouseButton.left))
        expectNoDifference(MouseButton.right, MouseButton(CGMouseButton.right))
        expectNoDifference(MouseButton.center, MouseButton(CGMouseButton.center))

        #expect(!MouseButton.left.isAuxiliary)
        #expect(!MouseButton.right.isAuxiliary)
        #expect(MouseButton.center.isAuxiliary)
        #expect(MouseButton.back.isAuxiliary)
        #expect(MouseButton.forward.isAuxiliary)
        expectNoDifference(MouseButton.forward.mask, 1 << 4)

        let mask = MouseButton.Mask(appKitPressedButtons: MouseButton.left.mask | MouseButton.back.mask)
        #expect(mask.contains(.left))
        #expect(mask.contains(.back))
        #expect(!mask.contains(.right))
        #expect(!mask.contains(.forward))
    }
}
