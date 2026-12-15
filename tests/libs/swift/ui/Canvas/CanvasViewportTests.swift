internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Pointer
internal import SwiftUI
internal import Testing

@testable internal import Canvas

// --- [SUITE] ---------------------------------------------------------------------------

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

    @Test func viewportThresholdsAndTransforms() throws {
        let viewport = try #require(CanvasViewport(nearestSamplingMinimumZoom: 3, pixelGridMinimumZoom: 10))
        #expect(!viewport.usesNearestSampling)
        #expect(!viewport.showsPixelGrid)

        expectNoDifference(CanvasViewport(scale: 0)?.scale, CanvasViewport.defaultScaleRange.lowerBound)
        expectNoDifference(CanvasViewport(scaleRange: 0...1), nil)
        expectNoDifference(CanvasViewport(scale: .nan), nil)
        expectNoDifference(CanvasViewport(backingScale: 0), nil)
        expectNoDifference(CanvasViewport(viewportSize: CGSize(width: -1, height: 100)), nil)
        expectNoDifference(CanvasViewport(nearestSamplingMinimumZoom: 0), nil)
        expectNoDifference(CanvasViewport(pixelGridMinimumZoom: .nan), nil)

        let anchor = CGPoint(x: 120, y: 80)
        let nearest = viewport.transformed(to: 3, anchoredAt: anchor)
        let grid = nearest.transformed(to: 10, anchoredAt: anchor)
        let rotated = grid.transformed(anchoredAt: anchor, rotation: .degrees(45))
        let normalized = rotated.transformed(to: rotated.scale, anchoredAt: anchor, rotation: .degrees(540))
        #expect(nearest.usesNearestSampling)
        #expect(!nearest.showsPixelGrid)
        #expect(grid.showsPixelGrid)
        expectNoDifference(normalized.rotation.radians, .pi)
        [nearest, grid, rotated, normalized].forEach { state in
            let world = anchor.applying(state.viewportToWorld)
            #expect(abs(world.x - anchor.x) < 1e-6)
            #expect(abs(world.y - anchor.y) < 1e-6)
        }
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
        let hasPositiveDuration = curve.duration > 0
        #expect(hasPositiveDuration)
        expectNoDifference(curve.displacement(at: 0), .zero)
        let terminal = curve.displacement(at: curve.duration)
        let terminalOK = abs(terminal.width - curve.totalDisplacement.width) < 1e-4 && abs(terminal.height - curve.totalDisplacement.height) < 1e-4
        #expect(terminalOK)
        expectNoDifference(curve.velocity(at: curve.duration), .zero)
    }

    @Test func logZoomSpringInterpolation() throws {
        let spring = try #require(LogZoomSpring(startScale: 1.0, targetScale: 4.0, anchor: CGPoint(x: 50, y: 50), spring: .snappy(duration: 0.3, extraBounce: 0)))
        let positiveSettling = spring.settlingDuration > 0
        #expect(positiveSettling)
        expectNoDifference(spring.scale(at: 0), 1.0)
        let mid = spring.scale(at: spring.settlingDuration * 0.25)
        let midOK = mid > 1.0 && mid < 4.0
        #expect(midOK)
        expectNoDifference(spring.scale(at: spring.settlingDuration), 4.0)
        #expect(spring.isSettled(at: spring.settlingDuration))
    }

    @Test func wheelSequenceRouting() throws {
        let began = WheelTiming(direct: .began, timestamp: 1)
        let update = WheelTiming(direct: .changed, timestamp: 2)
        let release = WheelTiming(direct: .ended, timestamp: 3)
        let momentum = WheelTiming(direct: [], timestamp: 3.01, momentum: .changed)
        let ended = WheelTiming(direct: [], timestamp: 4, momentum: .ended)
        let idle = WheelOwnership<CanvasWheelMode>.idle
        let policy = CanvasWheelPolicy()
        let anchor = CGPoint(x: 12, y: 22)
        let zoom = CanvasWheelMode.zoom(anchor: anchor)
        let delta = CGVector(dx: 1, dy: -4)
        let command = WheelEvent(delta: delta, unit: .points, timing: began, modifiers: .command)
        let plain = WheelEvent(delta: delta, unit: .points, timing: began)
        let pan = idle.routing(began) { CanvasWheelMode(plain, at: anchor, policy: policy) }
        expectNoDifference(pan.owner, .pan)
        #expect(pan.startsSequence)
        let moving = pan.ownership.routing(update) { zoom }
        expectNoDifference(moving.owner, .pan)
        #expect(!moving.startsSequence)
        let impulse = moving.ownership.routing(WheelTiming(direct: [], timestamp: 2.05)) { zoom }
        expectNoDifference(impulse.owner, zoom)
        expectNoDifference(impulse.ownership, moving.ownership)
        let released = moving.ownership.routing(release) { nil }
        #expect(released.ownership.isAwaitingMomentum)
        let coast = released.ownership.routing(momentum) { nil }
        expectNoDifference(coast.owner, .pan)
        expectNoDifference(coast.ownership.routing(ended) { nil }.ownership, .idle)

        let magnified = idle.routing(update) { CanvasWheelMode(command, at: anchor, policy: policy) }
        #expect(magnified.startsSequence)
        expectNoDifference(magnified.owner, zoom)
        let handoff = magnified.ownership.routing(release) { nil }
        #expect(handoff.ownership.isAwaitingMomentum)
        let owner = try #require(handoff.ownership.routing(momentum) { nil }.owner)
        let sample = WheelEvent(delta: delta, unit: .points, timing: momentum, modifiers: .command)
        let viewport = CanvasViewport()
        expectNoDifference(owner.applying(sample, to: viewport, policy: policy), viewport)

        let cancellation = WheelTiming(direct: .cancelled, timestamp: 2.25)
        let cancelled = magnified.ownership.routing(cancellation) { nil }
        expectNoDifference(cancelled.owner, zoom)
        expectNoDifference(cancelled.ownership, .idle)
    }

    @Test func pointSnappingHysteresis() throws {
        let movingID = UUID()
        let firstID = UUID()
        let secondID = UUID()
        let snapping = try #require(CanvasPointSnapping(targets: [movingID: .zero, firstID: CGPoint(x: 100, y: 100), secondID: CGPoint(x: 117, y: 100)], excluding: movingID, viewportRadii: 8...12))

        let noSnap = snapping.target(near: .zero, in: .identity, retaining: nil) == nil
        #expect(noSnap)
        expectNoDifference(snapping.target(near: CGPoint(x: 105, y: 100), in: .identity, retaining: nil)?.key, firstID)
        expectNoDifference(snapping.target(near: CGPoint(x: 109, y: 100), in: .identity, retaining: firstID)?.key, firstID)
        expectNoDifference(snapping.target(near: CGPoint(x: 113, y: 100), in: .identity, retaining: firstID)?.key, secondID)
    }
}
