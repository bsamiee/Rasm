import AppKit
import CoreGraphics
import CustomDump
import Foundation
import Graphics
import SwiftUI
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Canvas Viewport & Navigation")
struct CanvasViewportTests {
    @Test("CanvasViewport enforces scale bounds, nearest sampling, pixel grid, and rotation")
    func viewportThresholdsAndTransforms() throws {
        var viewport = CanvasViewport()
        expectNoDifference(viewport.scaleRange, 0.001...32)
        #expect(!viewport.usesNearestSampling)
        #expect(!viewport.showsPixelGrid)

        #expect(CanvasViewport(scale: 0) == nil)
        #expect(CanvasViewport(scale: .nan) == nil)
        #expect(CanvasViewport(backingScale: 0) == nil)
        #expect(CanvasViewport(viewportSize: CGSize(width: -1, height: 100)) == nil)

        let anchor = CGPoint(x: 120, y: 80)
        let worldBeforeZoom = anchor.applying(viewport.viewportToWorld)
        viewport.zoom(to: 2.0, anchoredAt: anchor)
        #expect(viewport.usesNearestSampling)
        #expect(!viewport.showsPixelGrid)
        let worldAfterZoom = anchor.applying(viewport.viewportToWorld)
        #expect(abs(worldBeforeZoom.x - worldAfterZoom.x) < 1e-6)
        #expect(abs(worldBeforeZoom.y - worldAfterZoom.y) < 1e-6)

        viewport.zoom(to: 8.0, anchoredAt: anchor)
        #expect(viewport.usesNearestSampling)
        #expect(viewport.showsPixelGrid)

        let worldBeforeRotate = anchor.applying(viewport.viewportToWorld)
        viewport.rotate(by: .degrees(45), anchoredAt: anchor)
        let worldAfterRotate = anchor.applying(viewport.viewportToWorld)
        #expect(abs(worldBeforeRotate.x - worldAfterRotate.x) < 1e-5)
        #expect(abs(worldBeforeRotate.y - worldAfterRotate.y) < 1e-5)

        viewport.rotate(to: .degrees(540), anchoredAt: anchor)
        #expect(abs(viewport.rotation.radians - .pi) < 1e-6)
    }

    @Test("CanvasViewport fit and resize preserve followsFit and display backing scale")
    func viewportFitAndResize() throws {
        var viewport = CanvasViewport()
        let content = CGRect(x: 0, y: 0, width: 200, height: 100)
        viewport.fit(content, in: CGRect(x: 0, y: 0, width: 400, height: 400), margin: 0, maximumScale: 2)
        #expect(viewport.followsFit)
        #expect(abs(viewport.scale - 2.0) < 1e-6)

        viewport.resize(to: CGSize(width: 100, height: 100), backingScale: 2.0, contentBounds: content, maximumFitScale: 2)
        #expect(abs(viewport.scale - 0.5) < 1e-6)
        expectNoDifference(viewport.backingScale, 2.0)
        expectNoDifference(viewport.presented.effectiveBackingScale, 1.0)

        viewport.pan(by: CGSize(width: 10.3, height: -4.7))
        #expect(!viewport.followsFit)
        let aligned = viewport.presented.pixelAlignedOffset
        expectNoDifference((aligned.x * 2).rounded(), aligned.x * 2)
        expectNoDifference((aligned.y * 2).rounded(), aligned.y * 2)
    }

    @Test("DecelerationCurve closed-form displacement matches terminal integral")
    func decelerationCurveClosedForm() {
        let curve = DecelerationCurve(initialVelocity: CGVector(dx: 1200, dy: -600))
        #expect(curve.duration > 0)
        expectNoDifference(curve.displacement(at: 0), .zero)
        let terminal = curve.displacement(at: curve.duration)
        #expect(abs(terminal.width - curve.totalDisplacement.width) < 1e-4)
        #expect(abs(terminal.height - curve.totalDisplacement.height) < 1e-4)
        expectNoDifference(curve.velocity(at: curve.duration), .zero)
    }

    @Test("RubberBandConstraint analytical derivative and inverse match exact formula")
    func rubberBandDerivativeAndInverse() {
        let constraint = RubberBandConstraint(dimension: 200, coefficient: 0.55)
        let distance = 80.0
        let displaced = constraint.displaced(for: distance)
        #expect(displaced > 0 && displaced < 200)
        let inverted = constraint.inverse(for: displaced)
        #expect(abs(inverted - distance) < 1e-6)

        let epsilon = 1e-6
        let numericDerivative = (constraint.displaced(for: distance + epsilon) - constraint.displaced(for: distance - epsilon)) / (2 * epsilon)
        let exactDerivative = constraint.derivative(at: distance)
        #expect(abs(numericDerivative - exactDerivative) < 1e-5)
    }

    @Test("LogZoomSpring interpolates monotonically in log space")
    func logZoomSpringInterpolation() throws {
        let spring = try #require(
            LogZoomSpring(
                startScale: 1.0,
                targetScale: 4.0,
                anchor: CGPoint(x: 50, y: 50),
                spring: .snappy(duration: 0.3, extraBounce: 0),
            )
        )
        #expect(spring.settlingDuration > 0)
        expectNoDifference(spring.scale(at: 0), 1.0)
        let mid = spring.scale(at: spring.settlingDuration * 0.25)
        #expect(mid > 1.0 && mid < 4.0)
        expectNoDifference(spring.scale(at: spring.settlingDuration), 4.0)
        #expect(spring.isSettled(at: spring.settlingDuration))
    }

    @Test("VelocityEstimator tracks 50ms sliding window and discards stale samples")
    func velocityEstimatorWindow() {
        var estimator = VelocityEstimator(windowDuration: 0.05)
        estimator.record(location: .zero, timestamp: 1.000)
        estimator.record(location: CGPoint(x: 100, y: 0), timestamp: 1.040)
        estimator.record(location: CGPoint(x: 110, y: 20), timestamp: 1.090)

        let velocity = estimator.velocity
        #expect(abs(velocity.dx - 200) < 1e-6)
        #expect(abs(velocity.dy - 400) < 1e-6)
    }

    @Test("CanvasWheelSequence routes direct pan, modifier zoom, and momentum")
    func wheelSequenceRouting() {
        var sequence = CanvasWheelSequence.idle
        expectNoDifference(sequence.route(.began, momentumPhase: [], modifiers: []), .pan)
        expectNoDifference(sequence.route(.changed, momentumPhase: [], modifiers: [.command]), .pan)
        expectNoDifference(sequence.route(.ended, momentumPhase: [], modifiers: []), nil)
        expectNoDifference(sequence.route([], momentumPhase: .changed, modifiers: []), .pan)
        expectNoDifference(sequence.route([], momentumPhase: .ended, modifiers: []), nil)

        var zoomSequence = CanvasWheelSequence.idle
        expectNoDifference(zoomSequence.route(.began, momentumPhase: [], modifiers: [.command]), .zoom)
        expectNoDifference(zoomSequence.route(.ended, momentumPhase: [], modifiers: [.command]), nil)
        expectNoDifference(zoomSequence.route([], momentumPhase: .changed, modifiers: [.command]), nil)
    }

    @Test("CanvasPointSnapping enforces capture radius, hysteresis, and exclusion")
    func pointSnappingHysteresis() throws {
        let movingID = UUID()
        let firstID = UUID()
        let secondID = UUID()
        let snapping = try #require(
            CanvasPointSnapping(
                targets: [
                    movingID: .zero,
                    firstID: CGPoint(x: 100, y: 100),
                    secondID: CGPoint(x: 115, y: 100),
                ],
                excluding: movingID,
                viewportRadii: 8...12,
            )
        )

        #expect(snapping.target(near: .zero, in: .identity, retaining: nil) == nil)
        expectNoDifference(snapping.target(near: CGPoint(x: 105, y: 100), in: .identity, retaining: nil)?.key, firstID)
        expectNoDifference(snapping.target(near: CGPoint(x: 110, y: 100), in: .identity, retaining: firstID)?.key, firstID)
        expectNoDifference(snapping.target(near: CGPoint(x: 113, y: 100), in: .identity, retaining: firstID)?.key, secondID)
    }
}
