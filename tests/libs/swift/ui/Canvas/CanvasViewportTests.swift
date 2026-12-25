internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Effects
internal import Foundation
internal import Pointer
internal import SwiftUI
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct CanvasViewportTests {
    @MainActor @Test func contentStandsWhereASurfaceShowsItOnlyWhileTheSurfaceLeads() throws {
        let live = CanvasViewport()
        let drawn = try #require(CanvasViewport(offset: CGPoint(x: 40, y: 0), viewportSize: CGSize(width: 200, height: 150)))
        let projection = CanvasProjection()
        let frame = projection.frame(of: drawn)
        frame.leads(true)
        frame.present()
        expectNoDifference(projection.displayed(live), drawn)
        frame.leads(false)
        frame.present()
        projection.frame(of: live).leads(true)
        expectNoDifference(projection.displayed(live), live)
    }

    @MainActor @Test func aSlowSurfaceNeverMovesContentBackBehindAFastOne() throws {
        let early = CanvasViewport()
        let late = try #require(CanvasViewport(offset: CGPoint(x: 40, y: 0), viewportSize: CGSize(width: 200, height: 150)))
        let projection = CanvasProjection()
        let (slow, fast) = (projection.frame(of: early), projection.frame(of: late))
        slow.leads(true)
        fast.leads(true)
        fast.present()
        slow.present()
        expectNoDifference(projection.displayed(early), late)
    }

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

    // --- [FLIGHT]

    private static func glides() throws -> [CanvasGlide] {
        let start = try #require(CanvasViewport(offset: CGPoint(x: 10, y: -20), rotation: .degrees(30), viewportSize: CGSize(width: 200, height: 100)))
        let anchor = CGPoint(x: 50, y: 70)
        let targets = [
            start.transformed(to: 4, anchoredAt: anchor), start.transformed(to: 1, anchoredAt: anchor, rotation: .degrees(170)), start.transformed(to: 0.5, anchoredAt: anchor, rotation: .degrees(-60))
        ]
        return try targets.map { target in try #require(CanvasGlide(from: start, to: target, spring: .smooth(duration: 0.3))) }
    }

    @Test func aGlideHoldsThePointItTurnsAndZoomsAboutAndEndsOnItsTarget() throws {
        let anchor = CGPoint(x: 50, y: 70)
        let glides = try Self.glides()
        glides.forEach { glide in
            let world = anchor.applying(glide.start.viewportToWorld)
            let strays = [0, 0.05, 0.1, 0.2].map { elapsed in
                let held = world.applying(glide.viewport(at: elapsed).worldToViewport)
                return hypot(held.x - anchor.x, held.y - anchor.y)
            }
            expectNoDifference(strays.filter { stray in stray > 1e-6 }, [])
            expectNoDifference(glide.viewport(at: glide.duration), glide.target)
        }
        let (lower, middle, upper) = (glides[0].viewport(at: 0).scale, glides[0].viewport(at: 0.1).scale, glides[0].target.scale)
        #expect(lower < middle)
        #expect(middle < upper)
    }

    @Test func aGlideThatOnlyPansFollowsALine() throws {
        let start = try #require(CanvasViewport(offset: CGPoint(x: 10, y: 20), viewportSize: CGSize(width: 200, height: 100)))
        let glide = try #require(CanvasGlide(from: start, to: start.translated(by: CGSize(width: 90, height: -30)), spring: .smooth(duration: 0.3)))
        let middle = glide.viewport(at: 0.1).offset
        let bend = (middle.x - 10) + 3 * (middle.y - 20)
        #expect(abs(bend) < 1e-6)
        expectNoDifference(glide.viewport(at: glide.duration), glide.target)
    }

    @Test func aHeadingOutlivesAResizeAndEndsWithTheNextMove() throws {
        let start = try #require(CanvasViewport(viewportSize: CGSize(width: 200, height: 100)))
        let target = start.transformed(to: 2, anchoredAt: .zero)
        let flying = start.flying(to: target)
        expectNoDifference(flying.settled, start)
        expectNoDifference(flying.destination, target)
        expectNoDifference(start.flying(to: start), start)
        expectNoDifference(flying.resized(to: CGSize(width: 300, height: 100), backingScale: 1).destination?.scale, 2)
        expectNoDifference(flying.translated(by: CGSize(width: 1, height: 0)).heading, nil)
    }

    @Test(arguments: [(1, 2), (2, 1), (1.04, 2)] as [(CGFloat, CGFloat)]) func aSmartZoomGoesCloserAndBackToTheWhole(scale: CGFloat, expected: CGFloat) throws {
        let content = CGRect(x: 0, y: 0, width: 200, height: 100)
        let viewport = try #require(CanvasViewport(scale: scale, viewportSize: content.size))
        let zoomed = viewport.magnifying(at: CGPoint(x: 20, y: 20), onto: nil, content: content, fit: CanvasFit(), style: .standard)
        expectNoDifference(zoomed.scale, expected)
    }

    // --- [REGION]

    @Test func aRegionHoldsStillForAShortPanAndHoldsAllThatIsVisible() throws {
        let viewport = try #require(CanvasViewport(offset: CGPoint(x: -10, y: -10), scale: 0.7, rotation: .degrees(20), viewportSize: CGSize(width: 200, height: 100)))
        let near = viewport.translated(by: CGSize(width: -0.5, height: -0.25))
        let pans = stride(from: 0, through: 900, by: 45).map { distance in viewport.translated(by: CGSize(width: distance, height: -distance)) }
        expectNoDifference(near.region, viewport.region)
        expectNoDifference(pans.filter { pan in !pan.region.world(margin: 0.001).contains(pan.visibleWorldBounds()) }, [])
        #expect(Set(pans.map(\.region.world)).count < pans.count)
        #expect(CanvasViewport().region.world.isNull)
    }

    @Test func aPictureDrawsAgainOnlyThePixelsThatChanged() throws {
        let viewport = try #require(CanvasViewport(scale: 2, backingScale: 2, viewportSize: CGSize(width: 100, height: 50)))
        let whole = CGRect(x: 0, y: 0, width: 200, height: 100)
        let world = CGRect(x: 5, y: 5, width: 10, height: 5)
        expectNoDifference(viewport.drawablePixels(changing: world, since: viewport), CGRect(x: 20, y: 20, width: 40, height: 20))
        expectNoDifference(viewport.drawablePixels(changing: .null, since: viewport), .null)
        expectNoDifference(viewport.drawablePixels(changing: nil, since: viewport), whole)
        expectNoDifference(viewport.drawablePixels(changing: world, since: viewport.translated(by: CGSize(width: 1, height: 0))), whole)
        expectNoDifference(viewport.drawablePixels(changing: world, since: nil), whole)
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
