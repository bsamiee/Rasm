internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerSampleTests {

    // --- [SURFACE]

    @Test(
        arguments: [
            (CGPoint(x: 60, y: 80), CGPoint(x: 10, y: 5), CGSize(width: 200, height: 100), CGPoint(x: 0.25, y: 0.75)),
            (CGPoint(x: -20, y: 130), .zero, CGSize(width: 200, height: 100), CGPoint(x: 0, y: 1)), (CGPoint(x: CGFloat.nan, y: 25), .zero, CGSize(width: 200, height: 100), CGPoint(x: 0, y: 0.25)),
            (CGPoint(x: 60, y: 80), .zero, CGSize(width: 0, height: 100), CGPoint(x: 0.5, y: 0.5))
        ] as [(CGPoint, CGPoint, CGSize, CGPoint)]) func aSurfaceReadsThePointerAsAShareOfItsSize(location: CGPoint, origin: CGPoint, size: CGSize, share: CGPoint)
    { expectNoDifference(PointerSample(location: location).surfaceInteraction(in: size, at: origin).normalizedLocation, share) }

    @Test(arguments: [(false, [], .idle), (true, [], .hovered), (true, .left, .pressed), (false, .left, .pressed)] as [(Bool, MouseButton.Mask, SurfaceInteraction.Phase)])
    func aPressLastsWhileItsButtonIsDownInsideTheSurfaceOrOut(isInside: Bool, buttons: MouseButton.Mask, phase: SurfaceInteraction.Phase) {
        expectNoDifference(PointerSample(pressedButtons: buttons, isInside: isInside).surfaceInteraction(in: CGSize(width: 200, height: 100)).phase, phase)
    }

    // --- [KEYS]

    @Test(
        arguments: [
            ([.capsLock, .control, .command], [.capsLock, .control, .command]), ([.shift, .control, .numericPad], [.shift, .control, .numericPad]),
            ([.option, .command, .numericPad, .function], [.option, .command, .numericPad])
        ] as [(NSEvent.ModifierFlags, EventModifiers)]) func eachHeldKeyReachesSwiftUIAsItself(flags: NSEvent.ModifierFlags, modifiers: EventModifiers)
    { expectNoDifference(EventModifiers(appKitFlags: flags), modifiers) }
}
