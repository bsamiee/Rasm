internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import EffectsLayout
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct OverlayTests {
    private static let bordered = WindowSnapshot(9, frame: CGRect(x: 100, y: 100, width: 400, height: 200))

    private static let move = WindowMove(
        window: WindowSnapshot(42, pid: 70, frame: CGRect(x: -150, y: 250, width: 300, height: 150), opacity: 0.75), to: CGRect(x: -100, y: 900, width: 150, height: 75))

    // --- [GEOMETRY]

    @Test func anArrangedWindowIsMeasuredWithinItsDisplay() {
        let item = WindowArrangementItem(id: 7, title: "Editor", frame: CGRect(x: 200, y: 100, width: 400, height: 300))
        expectNoDifference(item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600)), CGRect(x: 0.25, y: 1.0 / 6, width: 0.5, height: 0.5))
    }

    // --- [MENU]

    @Test(arguments: [(0, -90.0), (2, 0), (4, 90), (6, 180)]) func theMenuLightsTheSlotItRuns(slot: Int, middle: Double) throws {
        let (appearance, style) = (OverlayAppearance(menu: { part, _, _ in part == .slot(slot, isLit: true) ? [LayerBody(surface: nil, styles: [.fill(.white)])] : [] }), RadialMenuStyle.Sectors())
        var state = RadialMenuSession<Int>.Tracking((0..<8).map { slot in RadialItem(slot) }, style: .init(metrics: .standard, targeting: .sector))
        _ = state.receive(.activate(slot))
        let groups = state.groups(in: CGSize(width: 240, height: 240), style: style, layers: { part in appearance.menu(part, style, nil) })
        let lit = groups.flatMap { group -> [LayerFigure] in
            switch group.layer.outline {
            case .figures(let figures, _, _): figures
            case .bounds, .content: []
            }
        }
        let arcs = lit.map { figure -> Double? in
            switch figure {
            case .region(let region): 360 * Double(region.arc.x) - 90
            default: nil
            }
        }
        try #require(arcs.count == 1)
        let arc = try #require(arcs[0])
        #expect(abs(arc - middle) < 1e-9)
    }

    // --- [PREVIEWS]

    @Test(
        arguments: [
            (.cursor(CGPoint(x: 50, y: 60)), CGRect(x: 45, y: 55, width: 10, height: 10)), (.cursor(), CGRect(x: 5, y: 15, width: 10, height: 10)),
            (.targetCenter, CGRect(x: 695, y: 395, width: 10, height: 10)), (.targetWindow, CGRect(x: 30, y: 40, width: 500, height: 300)),
            (.windowFrame(CGRect(x: 10, y: 20, width: 300, height: 200)), CGRect(x: 10, y: 20, width: 300, height: 200))
        ] as [(ZonePreviewOrigin, CGRect)]) func aPreviewGrowsOutOfItsOrigin(origin: ZonePreviewOrigin, start: CGRect)
    {
        let frame = origin.frame(for: CGRect(x: 400, y: 200, width: 600, height: 400), cursor: CGPoint(x: 10, y: 20), windowFrame: CGRect(x: 30, y: 40, width: 500, height: 300), halfExtent: 5)
        expectNoDifference(frame, start)
    }

    @Test(
        arguments: [([0], [0, 1], CGRect(x: 0, y: 0, width: 816, height: 800)), ([2], [], CGRect(x: 832, y: 0, width: 400, height: 800)), ([5], [], CGRect(x: 0, y: 0, width: 1_232, height: 800))]
            as [(Set<Int>, Set<Int>, CGRect)]) func aPreviewTargetsTheZonesItSpansElseTheActiveOneElseTheDisplay(active: Set<Int>, spanned: Set<Int>, target: CGRect)
    {
        let zones = [0, 416, 832].map { x in CGRect(x: x, y: 0, width: 400, height: 800) }
        let preview = ZonePreviewSnapshot(displayID: 1, canvasBounds: CGRect(x: 0, y: 0, width: 1_232, height: 800), zoneRects: zones, activeIndices: active, spannedIndices: spanned)
        expectNoDifference(preview.target, target)
    }

    @Test func previewClipsThePaddedEntranceAndTargetAtEachDisplayBoundary() {
        let target = CGRect(x: 1_820, y: 200, width: 500, height: 800)
        let preview = ZonePreviewSnapshot(displayID: 2, canvasBounds: target, zoneRects: [target], activeIndices: [0], displays: connectedDisplays)
        let surfaces = preview.surfaces(from: CGRect(x: 1_700, y: 120, width: 10, height: 10), padding: 12)
        expectNoDifference(surfaces.map(\.display), connectedDisplays)
        expectNoDifference(surfaces.map(\.frame), [CGRect(x: 1_688, y: 108, width: 232, height: 904), CGRect(x: 1_920, y: 108, width: 412, height: 792)])
    }

    // --- [BORDERS]

    @Test(arguments: [(FocusBorderAlignment.inside, CGFloat(0), CGFloat(0)), (.center, 0, 2), (.outside, 0, 4), (.inside, 6, 18), (.center, 6, 20), (.outside, 6, 22)]) func aBorderKeepsRoomForItsGlow(
        alignment: FocusBorderAlignment, glow: CGFloat, margin: CGFloat
    ) throws {
        let drawing = try #require(FocusBorderConfiguration(alignment: alignment, thickness: 4, glowRadius: glow).drawing(around: Self.bordered))
        expectNoDifference(drawing.canvas, Self.bordered.frame.insetBy(dx: -margin - 2, dy: -margin - 2))
        expectNoDifference(drawing.frame.size, Self.bordered.frame.size)
    }

    @Test(arguments: FocusBorderStyle.allCases) func aBorderFinishesItsPulseWithinOneTurn(style: FocusBorderStyle) {
        let pulses = FocusBorderConfiguration(style: style).defaultLayers(of: Self.bordered).flatMap(\.styles).compactMap(\.line).map(\.line.wave.pulse)
        #expect(!pulses.isEmpty)
        #expect(pulses.allSatisfy { pulse in pulse.rise + pulse.hold + pulse.fall <= 1 })
    }

    // --- [MOVES]

    @Test func aPixelBudgetBuysWholeWindowsInOrder() {
        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        let moves = ([1, 2, 3] as [WindowSnapshot.ID]).map { id in WindowMove(window: WindowSnapshot(id, frame: frame), to: frame) }
        let requests = WindowTransitionOverlay.requests(for: moves, on: [], sharing: 2, density: 1)
        expectNoDifference(requests.map(\.move.id), [1, 2])
        expectNoDifference(requests.map(\.pixels), [1, 1])
    }

    @Test(arguments: [(Self.move.from, CGAffineTransform(a: 0.75, b: 0, c: 0, d: 0.75, tx: -12.5, ty: 306.25)), (Self.move.to, CGAffineTransform(a: 1.5, b: 0, c: 0, d: 1.5, tx: 12.5, ty: -306.25))])
    func aWindowIsShownHalfwayFromWhereverItStands(current: CGRect, transform: CGAffineTransform) { expectNoDifference(Self.move.transform(at: 0.5, from: current), transform) }

    @Test(
        arguments: [(0, CGRect(x: 50, y: 50, width: 300, height: 150)), (0.5, CGRect(x: 75, y: 375, width: 225, height: 112.5)), (1, CGRect(x: 100, y: 700, width: 150, height: 75))]
            as [(Double, CGRect)]) func aMovingWindowIsDrawnOnceOnItsWay(progress: Double, frame: CGRect)
    {
        let travel = Self.move.travel(in: CGRect(x: -200, y: 200, width: 1_000, height: 800))
        let groups = travel.groups(showing: nil, at: progress, as: .card, .standard, opacity: 0.75)
        expectNoDifference(groups.map(\.frame), [frame])
        expectNoDifference(groups.map(\.opacity), [0.75])
    }

    @Test(arguments: [(0, 0.0, 1.0), (0.25, 0, 0.5), (0.75, 1, 0.5), (1, 1, 1)] as [(Double, Double, Double)]) func aWindowFadesFromPlaceToPlaceUnderReducedMotion(
        progress: Double, place: Double, opacity: Double
    ) {
        let travel = Self.move.travel(in: .zero)
        let groups = travel.groups(showing: nil, at: progress, as: .genie, .standard, moves: false)
        expectNoDifference(groups.map(\.frame), [travel.frame(at: place)])
        expectNoDifference(groups.map(\.opacity), [opacity])
    }

    @Test(
        arguments: [
            (Self.move.window.record(), .success(true), nil), (Self.move.window.record(), .failure(.unanswered), .unanswered), (Self.move.window.record(), .success(false), .noSuchProcess),
            (WindowSnapshot(42, pid: 71).record(), .success(true), .noSuchProcess), (WindowSnapshot(42, pid: 70, ownerConnection: 9).record(), .success(true), .noSuchProcess),
            (WindowSnapshot(42, pid: 70, ownerConnection: nil).record(), .success(true), .unanswered), (nil, .success(true), .noSuchProcess)
        ] as [(WindowRecord?, Result<Bool, WindowServerError>, WindowServerError?)]) func aHiddenWindowIsRestoredToItsConfirmedOwnerAlone(
            found: WindowRecord?, living: Result<Bool, WindowServerError>, conflict: WindowServerError?
        )
    { expectNoDifference(Self.move.original.conflict(with: found) { _ throws(WindowServerError) in try living.get() }, conflict) }

    // --- [EDGE MARGINS]

    @Test(arguments: [(0, [2: .right]), (740, [0: .left]), (1_440, [0: .left, 1: .left])] as [(Double, [Int: Direction])]) func aColumnScrolledOutOfViewIsMarkedAtTheEdgeItLeftBy(
        offset: Double, margins: [Int: Direction]
    ) {
        let columns = (101...103).map { member in StripColumn(members: [member], width: .points(value: 700)) }
        let workspace = StripWorkspace(columns: columns, viewport: StripViewport(offset: offset), in: CGSize(width: 1_000, height: 800), policy: StripLayoutPolicy(gap: CGSize(width: 16, height: 16)))
        expectNoDifference(Dictionary(uniqueKeysWithValues: workspace.edgeMargins().map { margin in (margin.index, margin.edge) }), margins)
    }

    @Test(
        arguments: [
            (.left, CGRect(x: 0, y: 80, width: 4, height: 640)), (.right, CGRect(x: 996, y: 80, width: 4, height: 640)), (.up, CGRect(x: 100, y: 0, width: 800, height: 4)),
            (.down, CGRect(x: 100, y: 796, width: 800, height: 4))
        ] as [(Direction, CGRect)]) func aMarkerLiesAlongItsEdgeBetweenTheMargins(edge: Direction, band: CGRect)
    { expectNoDifference(WorkspaceNavigationConfiguration(marginWidth: 4, marginRatio: 0.1).band(along: edge, of: CGSize(width: 1_000, height: 800)), band) }

    // --- [EDITORS]

    @Test func desktopCaptureNormalizesOnlyIncludedWindowsInsideTheUsableDisplay() {
        let display = secondaryDisplay
        let window = WindowSnapshot(10, frame: CGRect(x: 2640, y: 40, width: 720, height: 860), displayID: display.id)
        let included = DesktopCaptureCandidate(id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, display: display)
        let excluded = DesktopCaptureCandidate<WindowSnapshot.ID>(id: 11, bundleID: window.bundleID, title: window.title, frame: display.bounds, display: display, isIncluded: false)
        let layout = ZoneLayout(name: "Dual", kind: .columns(count: 2))
        let capture = DesktopCaptureEditorModel(name: layout.name, displays: [display], windows: [included, excluded], activeLayout: layout)
        let expected = WorkspaceAppSnapshot(
            bundleID: window.bundleID, displayUUID: display.uuid, normalizedFrame: CGRect(x: 0.5, y: 0, width: 0.5, height: 1), zoneIndices: [1], windowTitle: window.title)
        expectNoDifference(capture.snapshot.apps, [expected])
    }

    @Test @MainActor func undoAndRedoStepThroughZoneEdits() {
        let (undo, target, first) = (UndoManager(), NSObject(), ZoneEditorModel(layout: ZoneLayout(name: "Undo", kind: .columns(count: 2)), referenceSize: CGSize(width: 1_000, height: 500)))
        undo.groupsByEvent = false
        let second = first.applying(.split(0, along: .vertical))
        var model = second
        undo.beginUndoGrouping()
        undo.registerUndo(to: first, in: Binding(get: { model }, set: { next in model = next }), named: "Split", on: target)
        undo.endUndoGrouping()
        undo.undo()
        expectNoDifference(model, first)
        undo.redo()
        expectNoDifference(model, second)
        withExtendedLifetime(target) {}
    }
}
