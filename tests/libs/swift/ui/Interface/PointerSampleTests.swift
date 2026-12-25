internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Pointer
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerSampleTests {

    // --- [VELOCITY]

    @Test func aSteadyPointerIsMeasuredCloserToItsSpeedWithEachSample() async {
        await propertyCheck(
            input: Gen.double(in: -4_000...4_000), Gen.double(in: 0...1), Gen.int(in: 0...20),
            perform: { speed, smoothing, count in
                var filter = PointerVelocityFilter(smoothing: smoothing)
                (0...count).map { Double($0) / 64 }.forEach { time in _ = filter.sample(location: CGPoint(x: speed * time, y: -2 * speed * time), timestamp: time) }
                let reached = speed * (1 - pow(1 - smoothing, Double(count)))
                #expect(abs(filter.velocity.dx - reached) < 1e-6)
                #expect(abs(filter.velocity.dy + 2 * reached) < 1e-6)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            (CGPoint(x: 30, y: 60), 1.375, true), (CGPoint(x: 30, y: 60), 1.376, false), (CGPoint(x: 30, y: 60), 1.125, false), (CGPoint(x: 30, y: 60), 1, false),
            (CGPoint(x: 30, y: 60), .infinity, false), (CGPoint(x: CGFloat.nan, y: 60), 1.25, false)
        ] as [(CGPoint, TimeInterval, Bool)]) func aPauseOrAnUnreadableSampleBringsThePointerToRest(location: CGPoint, time: TimeInterval, isMoving: Bool)
    {
        var filter = PointerVelocityFilter(maximumSampleGap: 0.25, smoothing: 0.5)
        _ = filter.sample(location: .zero, timestamp: 1)
        _ = filter.sample(location: CGPoint(x: 10, y: 20), timestamp: 1.125)
        _ = filter.sample(location: location, timestamp: time)
        #expect((filter.velocity != .zero) == isMoving)
    }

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
