internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Effects
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct CanvasViewportTests {
    private static func panned(_ x: CGFloat) throws -> CanvasViewport { try #require(CanvasViewport(offset: CGPoint(x: x, y: 0), viewportSize: CGSize(width: 200, height: 150))) }

    // --- [PROJECTION]

    @MainActor @Test func contentStandsWhereASurfaceShowsItOnlyWhileTheSurfaceLeads() throws {
        let (live, drawn, projection) = (CanvasViewport(), try Self.panned(40), CanvasProjection())
        let frame = projection.frame(of: drawn)
        frame.leads(true)
        frame.present()
        expectNoDifference(projection.displayed(live), drawn)
        frame.leads(false)
        frame.present()
        projection.frame(of: live).leads(true)
        expectNoDifference(projection.displayed(live), live)
    }

    @MainActor @Test func aFrameShownLateNeverMovesContentBackEvenToAnEqualPlace() throws {
        let projection = CanvasProjection()
        let places = try [40, 60, 40].map(Self.panned)
        let frames = places.map(projection.frame(of:))
        frames.prefix(2).forEach { frame in frame.leads(true) }
        let shown = [0, 2, 1].map { index in
            frames[index].present()
            return projection.displayed(CanvasViewport())
        }
        expectNoDifference(shown, [places[0], places[2], places[2]])
        frames[0].leads(false)
        expectNoDifference(projection.displayed(CanvasViewport()), places[2])
        frames[1].leads(false)
        expectNoDifference(projection.displayed(CanvasViewport()), CanvasViewport())
    }

    // --- [VIEWPORT]

    @Test(arguments: [(1, 1, 1, 0, true), (0, 1, 1, 0, false), (1, .nan, 1, 0, false), (1, 1, 0, 0, false), (1, 1, 1, -1, false)] as [(CGFloat, CGFloat, CGFloat, CGFloat, Bool)])
    func aViewportNothingCanBeDrawnInIsRefused(smallestScale: CGFloat, scale: CGFloat, backingScale: CGFloat, width: CGFloat, isUsable: Bool) {
        let viewport = CanvasViewport(scale: scale, backingScale: backingScale, viewportSize: CGSize(width: width, height: 100), scaleRange: smallestScale...2)
        expectNoDifference(viewport != nil, isUsable)
    }

    @Test(arguments: [(0.1, 0.5), (0.5, 0.5), (3, 3), (4, 4), (9, 4)] as [(CGFloat, CGFloat)]) func aScaleOutsideItsRangeStopsAtTheNearestEnd(requested: CGFloat, reached: CGFloat) throws {
        let viewport = try #require(CanvasViewport(scaleRange: 0.5...4))
        expectNoDifference(viewport.transformed(to: requested, anchoredAt: .zero).scale, reached)
        expectNoDifference(CanvasViewport(scale: requested, scaleRange: 0.5...4)?.scale, reached)
    }

    @Test(arguments: [(90, 90), (190, -170), (-190, 170), (450, 90)] as [(Double, Double)]) func aTurnReadsAsTheShorterWayRound(degrees: Double, read: Double) throws {
        let viewport = try #require(CanvasViewport(rotation: .degrees(degrees)))
        #expect(abs(viewport.rotation.degrees - read) < 1e-9)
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

    @Test func resizingPastContentExtentsCentersOnlyTheBoundedAxes() throws {
        let panned = try #require(CanvasViewport(offset: CGPoint(x: -10, y: -80), viewportSize: CGSize(width: 200, height: 100)))
        let expanded = CGSize(width: 500, height: 140)
        let bounded = panned.resized(to: expanded, backingScale: 2, within: CanvasExtent(content: CGRect(x: 0, y: 0, width: 300, height: 400)))
        expectNoDifference(bounded.offset, CGPoint(x: 100, y: -60))
        expectNoDifference(panned.resized(to: expanded, backingScale: 2).offset, CGPoint(x: 140, y: -60))
    }

    @Test func viewportFitAndResize() throws {
        let content = CGRect(x: 0, y: 0, width: 200, height: 100)
        let fit = CanvasFit(maximumScale: 2)
        let fitted = try #require(CanvasViewport().fitted(to: content, in: CGRect(x: 0, y: 0, width: 400, height: 400), policy: fit))
        #expect(fitted.followsFit)
        expectNoDifference(fitted.scale, 2)
        let resized = fitted.resized(to: CGSize(width: 100, height: 100), backingScale: 2, within: CanvasExtent(content: content, fit: fit))
        expectNoDifference(resized.scale, 0.5)
        expectNoDifference(resized.effectiveBackingScale, 1)
        let moved = resized.translated(by: CGSize(width: 10.3, height: -4.7))
        #expect(!moved.followsFit)
        let aligned = moved.pixelAlignedOffset
        expectNoDifference((aligned.x * 2).rounded(), aligned.x * 2)
        expectNoDifference((aligned.y * 2).rounded(), aligned.y * 2)
    }

    @Test(arguments: [(9.9, false), (10, true), (.nan, false)] as [(CGFloat, Bool)]) func pixelsAndTheirGridAppearAtTheZoomTheCallerSets(scale: CGFloat, showsUnits: Bool) {
        expectNoDifference(CanvasGridPolicy(unitMinimumZoom: 10).showsUnits(at: scale), showsUnits)
    }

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

    // --- [FLIGHT]

    @Test func aGlideHoldsThePointItTurnsAndZoomsAboutAndEndsOnItsTarget() throws {
        let start = try #require(CanvasViewport(offset: CGPoint(x: 10, y: -20), rotation: .degrees(30), viewportSize: CGSize(width: 200, height: 100)))
        let anchor = CGPoint(x: 50, y: 70)
        let targets = [
            start.transformed(to: 4, anchoredAt: anchor), start.transformed(to: 1, anchoredAt: anchor, rotation: .degrees(170)), start.transformed(to: 0.5, anchoredAt: anchor, rotation: .degrees(-60))
        ]
        let glides = try targets.map { target in try #require(CanvasGlide(from: start, to: target, spring: .smooth(duration: 0.3))) }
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

    @Test func decelerationCurveClosedForm() throws {
        let curve = CanvasCoast(initialVelocity: CGVector(dx: 1200, dy: -600))
        #expect(curve.duration > 0)
        expectNoDifference(curve.displacement(at: 0), .zero)
        expectNoDifference(curve.displacement(at: curve.duration * 2), curve.displacement(at: curve.duration))
        let total = curve.displacement(at: curve.duration)
        let horizontal = try #require(curve.arrival(at: total.width / 2, along: .horizontal))
        let vertical = try #require(curve.arrival(at: total.height / 2, along: .vertical))
        #expect(horizontal.time > 0 && horizontal.time < curve.duration)
        #expect(vertical.time > 0 && vertical.time < curve.duration)
        expectNoDifference(curve.arrival(at: total.width, along: .horizontal)?.time, nil)
        expectNoDifference(curve.arrival(at: -10, along: .horizontal)?.time, nil)
        expectNoDifference(curve.arrival(at: 10, along: .vertical)?.time, nil)
    }

    // --- [NAVIGATION]

    @Test func aPinchTakesThePanOverUntilThePointerLetsGo() throws {
        let pinched = try #require(Self.dragged().beginning(.transform(2, nil, CGPoint(x: 100, y: 50))))
        expectNoDifference(pinched.displaced, [.pointer])
        expectNoDifference(pinched.live.scale, 2)
        expectNoDifference(pinched.tracking(.pan(.pointer, CGSize(width: 50, height: 0), .zero, 0.1))?.live, nil)
        expectNoDifference(pinched.ending(.pointer).displaced, [])
    }

    @Test func aPlaceWrittenDuringAPanStaysThroughItsRelease() throws {
        let written = try Self.panned(90)
        let stale = try Self.navigator(written, motion: Self.dragged().motion)
        expectNoDifference(stale.live, written)
        #expect(try #require(stale.reconciled).motion == nil)
        expectNoDifference(stale.finishing(.pan(.pointer, CGSize(width: 40, height: 0), .zero, 0.1))?.viewport, written)
    }

    @Test(arguments: [(CGVector.zero, false), (CGVector(dx: 900, dy: 0), true)]) func aPanLetGoAtRestStaysAndOneLetGoInMotionCoasts(velocity: CGVector, coasts: Bool) throws {
        let released = try #require(Self.dragged().finishing(.pan(.pointer, CGSize(width: 20, height: 0), velocity, 0.1)))
        expectNoDifference(released.viewport.offset, CGPoint(x: 20, y: 0))
        #expect((released.motion?.flying != nil) == coasts)
    }

    @Test func anImpulseWhileAScrollAwaitsItsMomentumMovesOnFromIt() throws {
        func event(_ delta: CGVector, _ phase: NSEvent.Phase, at milliseconds: Int) -> WheelEvent {
            WheelEvent(delta: delta, unit: .points, timing: .init(direct: phase, timestamp: .milliseconds(milliseconds)))
        }
        let (began, impulse) = (event(CGVector(dx: 10, dy: 0), .began, at: 1_000), event(CGVector(dx: 0, dy: 5), [], at: 1_050))
        let waiting = try #require(Self.navigator(Self.panned(0)).scrolling(began, from: began, at: .zero)?.scrolling(event(.zero, .ended, at: 1_020)))
        let nudged = try #require(waiting.scrolling(impulse, from: impulse, at: .zero))
        expectNoDifference(nudged.viewport.offset, CGPoint(x: 10, y: 5))
        #expect(nudged.motion?.scrolling != nil)
    }

    @Test func anInterruptedHoldRefusesLaterMovesAndFinishesUntilANewGestureBegins() throws {
        enum State: Equatable {
            case idle
            case holding(CGFloat)
            case interrupted
        }
        func state(_ hold: CanvasHold<CGFloat>) -> State {
            switch hold {
            case .idle: .idle
            case .holding(let value): .holding(value)
            case .interrupted: .interrupted
            }
        }
        var drag = Drag(configuration: Drag.Configuration(minimumDistance: 0))
        let received = [
            drag.receive(.began(location: CGPoint(x: 10, y: 0), timestamp: 0)), drag.receive(.changed(location: CGPoint(x: 25, y: 0), timestamp: 1)),
            drag.receive(.ended(location: CGPoint(x: 40, y: 0), timestamp: 2))
        ]
        let (began, moved, ended) = try (#require(received[0]), #require(received[1]), #require(received[2]))
        let start: (Drag.Sample) -> CGFloat? = { sample in sample.location.x }
        let follow: (CGFloat, Drag.Sample) -> CGFloat? = { _, sample in sample.location.x }

        let started = CanvasHold<CGFloat>.idle.receiving(began, start: start, follow: follow)
        let afterMove = started.next.cancelled.receiving(moved, start: start, follow: follow)
        let afterEnd = afterMove.next.receiving(ended, start: start, follow: follow)
        let restarted = afterEnd.next.receiving(began, start: start, follow: follow)
        let landed = restarted.next.receiving(ended, start: start, follow: follow)
        expectNoDifference([state(started.next), state(afterMove.next), state(afterEnd.next), state(restarted.next), state(landed.next)], [.holding(10), .interrupted, .idle, .holding(10), .idle])
        expectNoDifference([started.landed, afterMove.landed, afterEnd.landed, restarted.landed, landed.landed], [nil, nil, nil, nil, 40])
    }

    @Test func commandZoomsAtThePointerAndMomentumLeavesTheScaleAlone() {
        let policy = CanvasWheelPolicy()
        let anchor = CGPoint(x: 12, y: 22)
        let viewport = CanvasViewport()
        let delta = CGVector(dx: 1, dy: -4)
        let began = WheelEvent.Timing(direct: .began, timestamp: .seconds(1))
        let momentum = WheelEvent.Timing(direct: [], timestamp: .milliseconds(1_050), momentum: .changed)
        let plain = WheelEvent(delta: delta, unit: .points, timing: began)
        let command = WheelEvent(delta: delta, unit: .points, timing: began, modifiers: .command)
        expectNoDifference(CanvasWheelMode(plain, at: anchor, policy: policy), .pan)
        let zoom = CanvasWheelMode(command, at: anchor, policy: policy)
        expectNoDifference(zoom, .zoom(anchor: anchor))
        #expect(zoom.applying(command, to: viewport, policy: policy).scale != viewport.scale)
        expectNoDifference(zoom.applying(WheelEvent(delta: delta, unit: .points, timing: momentum, modifiers: .command), to: viewport, policy: policy), viewport)
    }

    @Test func aHeldTargetLetsGoLaterThanItCaught() throws {
        let snapping = try #require(CanvasPointSnapping(targets: ["moving": .zero, "near": CGPoint(x: 100, y: 100), "next": CGPoint(x: 117, y: 100)], excluding: "moving", viewportRadii: 8...12))
        let visits: [(x: CGFloat, held: String?)] = [(0, nil), (105, nil), (110, nil), (109, "near"), (113, "near")]
        let caught = visits.map { x, held in snapping.target(near: CGPoint(x: x, y: x == 0 ? 0 : 100), in: .identity, retaining: held)?.key }
        expectNoDifference(caught, [nil, "near", "next", "near", "next"])
    }

    private static func navigator(_ viewport: CanvasViewport, motion: CanvasMotion? = nil) -> CanvasNavigator {
        CanvasNavigator(viewport: viewport, motion: motion, displaced: [], time: 0, extent: CanvasExtent(), navigation: .standard, snapping: .free, style: .standard, spring: .smooth)
    }

    private static func dragged() throws -> CanvasNavigator { try #require(navigator(panned(0)).beginning(.pan(.pointer, CGSize(width: 20, height: 0), .zero, 0))) }

    // --- [ZOOM]

    @Test func zoomControlsKeepSmallerContentCenteredAndPreserveUnboundedCanvases() throws {
        let content = CGRect(x: 0, y: 0, width: 300, height: 200)
        let viewport = try #require(CanvasViewport(offset: CGPoint(x: -75, y: -50), viewportSize: CGSize(width: 200, height: 150)))
        let bounded = CanvasZoomAction.zoomOut.applying(to: viewport, within: CanvasExtent(content: content), step: 2)
        expectNoDifference(bounded.offset, CGPoint(x: 25, y: 25))
        let free = CanvasZoomAction.zoomOut.applying(to: viewport, step: 2)
        expectNoDifference(free.offset, CGPoint(x: 12.5, y: 12.5))
        let translated = CanvasZoomAction.zoomOut.applying(to: viewport, in: viewport.bounds.offsetBy(dx: 30, dy: -30), within: CanvasExtent(content: content), step: 2)
        expectNoDifference(translated.offset, CGPoint(x: 55, y: -5))
    }

    @Test(arguments: [CGFloat.zero, 0.5, .infinity]) func invalidStepCannotReverseZoomDirection(_ step: CGFloat) {
        let viewport = CanvasViewport()
        expectNoDifference(CanvasZoomAction.zoomIn.applying(to: viewport, step: step), viewport)
        expectNoDifference(CanvasZoomAction.zoomOut.applying(to: viewport, step: step), viewport)
    }

    @Test(arguments: [(1, 2), (2, 1), (1.04, 2)] as [(CGFloat, CGFloat)]) func aSmartZoomGoesCloserAndBackToTheWhole(scale: CGFloat, expected: CGFloat) throws {
        let content = CGRect(x: 0, y: 0, width: 200, height: 100)
        let viewport = try #require(CanvasViewport(scale: scale, viewportSize: content.size))
        let zoomed = viewport.magnifying(at: CGPoint(x: 20, y: 20), onto: nil, within: CanvasExtent(content: content), style: .standard)
        expectNoDifference(zoomed.scale, expected)
    }

    @Test(
        arguments: [("+", .numericPad, .zoomIn), ("-", [.numericPad, .capsLock], .zoomOut), ("0", .numericPad, .fit), ("=", .capsLock, .zoomIn), ("0", .command, nil)]
            as [(Character, EventModifiers, CanvasZoomAction?)]) func zoomKeysWorkOnTheKeypadAndWithCapsLock(_ key: Character, _ modifiers: EventModifiers, _ action: CanvasZoomAction?)
    { expectNoDifference(CanvasZoomShortcuts().action(for: KeyEquivalent(key), modifiers), action) }
}
