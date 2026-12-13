import AppKit
import CoreGraphics
import CustomDump
import Foundation
internal import Pointer
import SwiftUI
import Testing

@testable internal import Canvas

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Canvas Viewport & Navigation") struct CanvasViewportTests {
    @Test("CanvasViewport enforces scale bounds, configurable thresholds, and anchor-preserving zoom/rotation") func viewportThresholdsAndTransforms() throws {
        var viewport = try #require(CanvasViewport(nearestSamplingMinimumZoom: 3.0, pixelGridMinimumZoom: 10.0))
        expectNoDifference(viewport.scaleRange, 0.001...32)
        #expect(!viewport.usesNearestSampling)
        #expect(!viewport.showsPixelGrid)

        expectNoDifference(CanvasViewport(scale: 0)?.scale, CanvasViewport.defaultScaleRange.lowerBound)
        let rejectsZeroRange = CanvasViewport(scaleRange: 0...1) == nil
        let rejectsNaN = CanvasViewport(scale: .nan) == nil
        let rejectsZeroBacking = CanvasViewport(backingScale: 0) == nil
        let rejectsNegViewport = CanvasViewport(viewportSize: CGSize(width: -1, height: 100)) == nil
        let rejectsZeroNearest = CanvasViewport(nearestSamplingMinimumZoom: 0) == nil
        let rejectsNaNGrid = CanvasViewport(pixelGridMinimumZoom: .nan) == nil
        #expect(rejectsZeroRange)
        #expect(rejectsNaN)
        #expect(rejectsZeroBacking)
        #expect(rejectsNegViewport)
        #expect(rejectsZeroNearest)
        #expect(rejectsNaNGrid)

        let anchor = CGPoint(x: 120, y: 80)
        let worldBeforeZoom = anchor.applying(viewport.viewportToWorld)
        viewport.zoom(to: 3.0, anchoredAt: anchor)
        #expect(viewport.usesNearestSampling)
        #expect(!viewport.showsPixelGrid)
        let worldAfterZoom = anchor.applying(viewport.viewportToWorld)
        let zoomOK = abs(worldBeforeZoom.x - worldAfterZoom.x) < 1e-6 && abs(worldBeforeZoom.y - worldAfterZoom.y) < 1e-6
        #expect(zoomOK)

        viewport.zoom(to: 10.0, anchoredAt: anchor)
        #expect(viewport.usesNearestSampling)
        #expect(viewport.showsPixelGrid)

        let worldBeforeRotate = anchor.applying(viewport.viewportToWorld)
        viewport.rotate(by: .degrees(45), anchoredAt: anchor)
        let worldAfterRotate = anchor.applying(viewport.viewportToWorld)
        let rotateOK = abs(worldBeforeRotate.x - worldAfterRotate.x) < 1e-5 && abs(worldBeforeRotate.y - worldAfterRotate.y) < 1e-5
        #expect(rotateOK)

        viewport.rotate(to: .degrees(540), anchoredAt: anchor)
        let normalizedOK = abs(viewport.rotation.radians - .pi) < 1e-6
        #expect(normalizedOK)
    }

    @Test("CanvasViewport fit, resize, and pixelAlignedOffset preserve followsFit and backing scale") func viewportFitAndResize() {
        var viewport = CanvasViewport()
        let content = CGRect(x: 0, y: 0, width: 200, height: 100)
        viewport.fit(content, in: CGRect(x: 0, y: 0, width: 400, height: 400), margin: 0, maximumScale: 2)
        #expect(viewport.followsFit)
        let doubleScaleOK = abs(viewport.scale - 2.0) < 1e-6
        #expect(doubleScaleOK)

        viewport.resize(to: CGSize(width: 100, height: 100), backingScale: 2.0, contentBounds: content, maximumFitScale: 2)
        let halfScaleOK = abs(viewport.scale - 0.5) < 1e-6
        #expect(halfScaleOK)
        expectNoDifference(viewport.backingScale, 2.0)
        expectNoDifference(viewport.effectiveBackingScale, 1.0)

        viewport.pan(by: CGSize(width: 10.3, height: -4.7))
        #expect(!viewport.followsFit)
        let aligned = viewport.pixelAlignedOffset
        expectNoDifference((aligned.x * 2).rounded(), aligned.x * 2)
        expectNoDifference((aligned.y * 2).rounded(), aligned.y * 2)
    }

    @Test("CanvasCoast closed-form displacement matches terminal integral") func decelerationCurveClosedForm() {
        let curve = CanvasCoast(initialVelocity: CGVector(dx: 1200, dy: -600))
        let hasPositiveDuration = curve.duration > 0
        #expect(hasPositiveDuration)
        expectNoDifference(curve.displacement(at: 0), .zero)
        let terminal = curve.displacement(at: curve.duration)
        let terminalOK = abs(terminal.width - curve.totalDisplacement.width) < 1e-4 && abs(terminal.height - curve.totalDisplacement.height) < 1e-4
        #expect(terminalOK)
        expectNoDifference(curve.velocity(at: curve.duration), .zero)
    }

    @Test("LogZoomSpring interpolates monotonically in log space with precomputed settling") func logZoomSpringInterpolation() throws {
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

    @Test("Canvas preserves the admitted wheel owner through modifier changes and momentum") func wheelSequenceRouting() throws {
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

    @Test("CanvasPointSnapping enforces capture radius, hysteresis, and exclusion") func pointSnappingHysteresis() throws {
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
