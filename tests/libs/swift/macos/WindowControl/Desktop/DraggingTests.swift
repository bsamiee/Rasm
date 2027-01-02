internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer
internal import PropertyBased
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let corner = bottomRight.origin

// --- [FIXTURES] ------------------------------------------------------------------------

private func resize(_ phase: GesturePhase, to cursor: CGPoint) -> DesktopEvent { quarters[0].hover(at: cursor, phase: phase, kind: .resize(edges: [.right, .down]), isModifierDrag: true) }

// --- [TESTS] ---------------------------------------------------------------------------

struct DraggingTests {

    // --- [RESIZING]

    @Test func fourWindowsMeetWhereTheirCornerIsDragged() async {
        await propertyCheck(
            input: zip(Gen.int(in: 0...8), Gen.int(in: 0...8)).array(of: 1...6),
            perform: { path in
                var state = DesktopState(quarters)
                let cursors = path.map { column, row in CGPoint(x: 320 + 160 * column, y: 240 + 80 * row) }
                let end = cursors.last ?? corner
                ([resize(.began, to: corner)] + cursors.map { cursor in resize(.changed, to: cursor) } + [resize(.ended, to: end)]).forEach { event in state.perform(event) }
                let (left, right) = usableScreen.divided(atDistance: end.x - usableScreen.minX, from: .minXEdge)
                let (upperLeft, lowerLeft) = left.divided(atDistance: end.y - left.minY, from: .minYEdge)
                let (upperRight, lowerRight) = right.divided(atDistance: end.y - right.minY, from: .minYEdge)
                expectNoDifference(state.windows.mapValues(\.frame), [1: upperLeft, 2: upperRight, 3: lowerLeft, 4: lowerRight])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func oneUndoTakesBackAWholeResize() {
        var state = DesktopState(quarters)
        [resize(.began, to: corner), resize(.changed, to: CGPoint(x: 1_100, y: 650)), resize(.changed, to: CGPoint(x: 1_060, y: 640)), resize(.ended, to: CGPoint(x: 1_020, y: 620))].forEach { event in
            state.perform(event)
        }
        quarters.forEach { window in state.perform(.execute(command: .place(.undo), target: .window(id: window.id))) }
        expectNoDifference(quarters.map { window in state.windows[window.id]?.frame }, quarters.map(\.frame))
    }

    @Test(
        arguments: [
            (quarters[1], CGRect(x: 1_100, y: 40, width: 820, height: 520)), (WindowSnapshot(2, frame: topRight, spaceID: 11), topRight),
            (quarters[1].with { window in window.isMinimized = true }, topRight), (quarters[1].with { window in window.isHidden = true }, topRight),
            (quarters[1].with { window in window.isFullscreen = true }, topRight)
        ] as [(WindowSnapshot, CGRect)]) func onlyAWindowInViewMakesRoomForTheOneBesideIt(neighbor: WindowSnapshot, frame: CGRect)
    {
        var state = DesktopState([quarters[0], neighbor])
        [resize(.began, to: corner), resize(.changed, to: CGPoint(x: 1_100, y: 560))].forEach { event in state.perform(event) }
        expectNoDifference(state.windows[2]?.frame, frame)
    }

    // --- [DRAGGING]

    @Test(arguments: [GesturePhase.ended, .cancelled]) func aWindowThatWasSeeThroughIsSoAgainAfterItsDrag(ending: GesturePhase) throws {
        var policy = DesktopPolicy.standard
        policy.makeDraggedWindowTransparent = true
        policy.dragOpacity = 0.6
        var state = DesktopState([], policy: policy)
        _ = state.reduce(.windowsObserved([WindowSnapshot(15, opacity: 0.85)]))
        let live = try #require(state.windows[15])
        let source = DragSource(window: live.record(), origin: CGPoint(x: 200, y: 110), creationRank: live.creationRank, target: live)
        let effects = [.began, ending].flatMap { phase in state.reduce(.input(.dragHover(DragHoverEvent(source: source, cursor: source.origin, phase: phase)))) }
        let expected = [policy.dragOpacity, live.opacity].map { alpha in DesktopEffect.setWindowAlpha(window: live, alpha: alpha) }
        expectNoDifference(effects, expected)
    }

    @Test(arguments: [CGFloat(0), 200, 959]) func aSnappedWindowTakesItsOwnSizeUnderThePointerThatDragsIt(x: CGFloat) throws {
        var policy = DesktopPolicy.standard
        policy.restoreWindowFrameOnDrag = true
        var state = DesktopState([WindowSnapshot(15, frame: standing)], policy: policy)
        let cursor = CGPoint(x: x, y: 60)
        state.run(.place(.half(.left)))
        _ = state.reduce(try #require(state.windows[15]).hover(at: cursor, phase: .began))
        let frame = try #require(state.windows[15]?.frame)
        expectNoDifference(frame.size, standing.size)
        #expect(frame.contains(cursor))
    }

    @Test(arguments: [([0, 1], CGRect(x: 0, y: 40, width: 1_280, height: 1_040)), ([2], CGRect(x: 1_280, y: 40, width: 640, height: 1_040)), ([2], nil)] as [([Int], CGRect?)])
    func aDropTakesTheZonesItsPreviewShowed(indices: [Int], preview: CGRect?) throws {
        let thirds = ZoneLayout(name: "Thirds", kind: .columns(count: 3))
        let resolved = thirds.resolved(in: usableScreen)
        let selection = ZonePreview.Selection(display: primaryDisplay, surface: primarySurface, zones: resolved, indices: indices)
        let zone = ZonePreview(selections: [selection], frame: try #require(resolved.combinedZonesRect(indices)))
        let window = WindowSnapshot(15, frame: standing)
        let hover = { (phase: GesturePhase, zone: ZonePreview?) in window.hover(at: CGPoint(x: 700, y: 300), phase: phase, zonePreview: zone) }
        var state = DesktopState([window])
        state.zones = state.zones.registering(thirds).assigning(thirds.id, to: primarySurface)
        [hover(.began, nil), hover(.changed, preview.map { _ in zone })].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.overlays.preview?.target, preview)
        _ = state.reduce(hover(.ended, zone))
        expectNoDifference(state.windows[15]?.frame, preview ?? standing)
    }
}
