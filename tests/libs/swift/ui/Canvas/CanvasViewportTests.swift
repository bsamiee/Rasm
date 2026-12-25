internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Pointer
internal import SwiftUI
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct CanvasViewportTests {
    @Test func zoomControlsKeepSmallerContentCenteredAndPreserveUnboundedCanvases() throws {
        let content = CGRect(x: 0, y: 0, width: 300, height: 200)
        let viewport = try #require(CanvasViewport(offset: CGPoint(x: -75, y: -50), viewportSize: CGSize(width: 200, height: 150)))
        let bounded = CanvasZoomAction.zoomOut.applying(to: viewport, content: content, step: 2)
        expectNoDifference(bounded.offset, CGPoint(x: 25, y: 25))
        let free = CanvasZoomAction.zoomOut.applying(to: viewport, step: 2)
        expectNoDifference(free.offset, CGPoint(x: 12.5, y: 12.5))
        let translated = CanvasZoomAction.zoomOut.applying(to: viewport, in: viewport.bounds.offsetBy(dx: 30, dy: -30), content: content, step: 2)
        expectNoDifference(translated.offset, CGPoint(x: 55, y: -5))
    }

    @Test(arguments: [CGFloat.zero, 0.5, .infinity]) func invalidStepCannotReverseZoomDirection(_ step: CGFloat) {
        let viewport = CanvasViewport()
        expectNoDifference(CanvasZoomAction.zoomIn.applying(to: viewport, step: step), viewport)
        expectNoDifference(CanvasZoomAction.zoomOut.applying(to: viewport, step: step), viewport)
    }

    @Test(
        arguments: [(1, 1, 1, 0, 1, true), (0, 1, 1, 0, 1, false), (1, .nan, 1, 0, 1, false), (1, 1, 0, 0, 1, false), (1, 1, 1, -1, 1, false), (1, 1, 1, 0, 0, false), (1, 1, 1, 0, .nan, false)]
            as [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, Bool)]) func aViewportNothingCanBeDrawnInIsRefused(
            smallestScale: CGFloat, scale: CGFloat, backingScale: CGFloat, width: CGFloat, threshold: CGFloat, isUsable: Bool
        )
    {
        let viewports = [(threshold, 1), (1, threshold)].map { sampling, grid in
            CanvasViewport(
                scale: scale, backingScale: backingScale, viewportSize: CGSize(width: width, height: 100), scaleRange: smallestScale...2, nearestSamplingMinimumZoom: sampling,
                pixelGridMinimumZoom: grid)
        }
        expectNoDifference(viewports.map { viewport in viewport != nil }, [isUsable, isUsable])
    }

    @Test(arguments: [(0.1, 0.5), (0.5, 0.5), (3, 3), (4, 4), (9, 4)] as [(CGFloat, CGFloat)]) func aScaleOutsideItsRangeStopsAtTheNearestEnd(requested: CGFloat, reached: CGFloat) throws {
        let viewport = try #require(CanvasViewport(scaleRange: 0.5...4))
        expectNoDifference(viewport.transformed(to: requested, anchoredAt: .zero).scale, reached)
        expectNoDifference(CanvasViewport(scale: requested, scaleRange: 0.5...4)?.scale, reached)
    }

    @Test(arguments: [(2.9, false, false), (3, true, false), (9.9, true, false), (10, true, true)] as [(CGFloat, Bool, Bool)]) func pixelsAndTheirGridAppearAtTheZoomTheCallerSets(
        scale: CGFloat, showsPixels: Bool, showsGrid: Bool
    ) throws {
        let viewport = try #require(CanvasViewport(scale: scale, nearestSamplingMinimumZoom: 3, pixelGridMinimumZoom: 10))
        expectNoDifference([viewport.usesNearestSampling, viewport.showsPixelGrid], [showsPixels, showsGrid])
    }

    @Test(arguments: [0.4, 3, 10] as [CGFloat], [0, 45, 200] as [Double]) func zoomingAndTurningKeepThePointUnderThePointer(scale: CGFloat, degrees: Double) throws {
        let viewport = try #require(CanvasViewport(offset: CGPoint(x: -35, y: 60), scale: 1.5, rotation: .degrees(20)))
        let pointer = CGPoint(x: 120, y: 80)
        let turned = viewport.transformed(to: scale, anchoredAt: pointer, rotation: .degrees(degrees))
        let landed = pointer.applying(viewport.viewportToWorld).applying(turned.worldToViewport)
        #expect(hypot(landed.x - pointer.x, landed.y - pointer.y) < 1e-6)
        let edge = CGVector(dx: turned.worldToViewport.a, dy: turned.worldToViewport.b)
        #expect(hypot(edge.dx - scale * cos(degrees * .pi / 180), edge.dy - scale * sin(degrees * .pi / 180)) < 1e-6)
    }

    @Test(arguments: [(90, 90), (190, -170), (-190, 170), (450, 90)] as [(Double, Double)]) func aTurnReadsAsTheShorterWayRound(degrees: Double, read: Double) throws {
        let viewport = try #require(CanvasViewport(rotation: .degrees(degrees)))
        #expect(abs(viewport.rotation.degrees - read) < 1e-9)
    }

    @Test func resizingPastContentExtentsCentersOnlyTheBoundedAxes() throws {
        let panned = try #require(CanvasViewport(offset: CGPoint(x: -10, y: -80), viewportSize: CGSize(width: 200, height: 100)))
        let expanded = CGSize(width: 500, height: 140)
        let bounded = panned.resized(to: expanded, backingScale: 2, contentBounds: CGRect(x: 0, y: 0, width: 300, height: 400))
        expectNoDifference(bounded.offset, CGPoint(x: 100, y: -60))
        expectNoDifference(panned.resized(to: expanded, backingScale: 2).offset, CGPoint(x: 140, y: -60))
    }

    @Test func viewportFitAndResize() throws {
        let content = CGRect(x: 0, y: 0, width: 200, height: 100)
        let fit = CanvasFit(maximumScale: 2)
        let fitted = try #require(CanvasViewport().fitted(to: content, in: CGRect(x: 0, y: 0, width: 400, height: 400), policy: fit))
        #expect(fitted.followsFit)
        expectNoDifference(fitted.scale, 2)
        let resized = fitted.resized(to: CGSize(width: 100, height: 100), backingScale: 2, contentBounds: content, fit: fit)
        expectNoDifference(resized.scale, 0.5)
        expectNoDifference(resized.effectiveBackingScale, 1)
        let moved = resized.translated(by: CGSize(width: 10.3, height: -4.7))
        #expect(!moved.followsFit)
        let aligned = moved.pixelAlignedOffset
        expectNoDifference((aligned.x * 2).rounded(), aligned.x * 2)
        expectNoDifference((aligned.y * 2).rounded(), aligned.y * 2)
    }

    @Test func decelerationCurveClosedForm() {
        let curve = CanvasCoast(initialVelocity: CGVector(dx: 1200, dy: -600))
        #expect(curve.duration > 0)
        expectNoDifference(curve.displacement(at: 0), .zero)
        expectNoDifference(curve.displacement(at: curve.duration * 2), curve.displacement(at: curve.duration))
    }

    @Test func logZoomSpringInterpolation() throws {
        let spring = try #require(LogZoomSpring(startScale: 1.0, targetScale: 4.0, anchor: CGPoint(x: 50, y: 50), spring: .snappy(duration: 0.3, extraBounce: 0)))
        #expect(spring.settlingDuration > 0)
        expectNoDifference(spring.scale(at: 0), 1.0)
        let mid = spring.scale(at: spring.settlingDuration * 0.25)
        #expect(mid > 1.0)
        #expect(mid < 4.0)
        expectNoDifference(spring.scale(at: spring.settlingDuration), 4.0)
        #expect(spring.isSettled(at: spring.settlingDuration))
    }

    @Test func commandZoomsAtThePointerAndMomentumLeavesTheScaleAlone() {
        let policy = CanvasWheelPolicy()
        let anchor = CGPoint(x: 12, y: 22)
        let viewport = CanvasViewport()
        let delta = CGVector(dx: 1, dy: -4)
        let began = WheelEvent.Timing(direct: .began, timestamp: 1)
        let momentum = WheelEvent.Timing(direct: [], timestamp: 1.05, momentum: .changed)
        let plain = WheelEvent(delta: delta, unit: .points, timing: began)
        let command = WheelEvent(delta: delta, unit: .points, timing: began, modifiers: .command)
        expectNoDifference(CanvasWheelMode(plain, at: anchor, policy: policy), .pan)
        let zoom = CanvasWheelMode(command, at: anchor, policy: policy)
        expectNoDifference(zoom, .zoom(anchor: anchor))
        #expect(zoom.applying(command, to: viewport, policy: policy).scale != viewport.scale)
        expectNoDifference(zoom.applying(WheelEvent(delta: delta, unit: .points, timing: momentum, modifiers: .command), to: viewport, policy: policy), viewport)
    }

    @Test func pointSnappingHysteresis() throws {
        let movingID = UUID()
        let firstID = UUID()
        let secondID = UUID()
        let snapping = try #require(CanvasPointSnapping(targets: [movingID: .zero, firstID: CGPoint(x: 100, y: 100), secondID: CGPoint(x: 117, y: 100)], excluding: movingID, viewportRadii: 8...12))

        expectNoDifference(snapping.target(near: .zero, in: .identity, retaining: nil)?.key, nil)
        expectNoDifference(snapping.target(near: CGPoint(x: 105, y: 100), in: .identity, retaining: nil)?.key, firstID)
        expectNoDifference(snapping.target(near: CGPoint(x: 109, y: 100), in: .identity, retaining: firstID)?.key, firstID)
        expectNoDifference(snapping.target(near: CGPoint(x: 113, y: 100), in: .identity, retaining: firstID)?.key, secondID)
    }

    @Test(
        arguments: [("+", .numericPad, .zoomIn), ("-", [.numericPad, .capsLock], .zoomOut), ("0", .numericPad, .fit), ("=", .capsLock, .zoomIn), ("0", .command, nil)]
            as [(Character, EventModifiers, CanvasZoomAction?)]) func zoomKeysWorkOnTheKeypadAndWithCapsLock(_ key: Character, _ modifiers: EventModifiers, _ action: CanvasZoomAction?)
    { expectNoDifference(CanvasZoomShortcuts().action(for: KeyEquivalent(key), modifiers), action) }
}
