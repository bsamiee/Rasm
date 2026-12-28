internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import OverlayLayout
internal import Rendering
internal import SwiftUI
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowHUDSurfacesTests {
    @Test func anArrangedWindowIsMeasuredWithinItsDisplay() {
        let item = WindowArrangementItem(id: 7, title: "Editor", frame: CGRect(x: 200, y: 100, width: 400, height: 300))
        expectNoDifference(item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600)), CGRect(x: 0.25, y: 1.0 / 6, width: 0.5, height: 0.5))
    }

    @Test func aWindowDraggedDownInQuartzMovesDownInAppKit() { expectNoDifference(CGPoint(x: 100, y: 500).moved(byQuartz: CGSize(width: 40, height: 25)), CGPoint(x: 140, y: 475)) }

    @Test(arguments: [(0, SIMD2<Float>(0, -1)), (2, SIMD2(1, 0)), (4, SIMD2(0, 1)), (6, SIMD2(-1, 0))]) func theMenuLightsTheSlotItRuns(slot: Int, direction: SIMD2<Float>) {
        let configuration = RadialMenuConfiguration()
        let viewport = HUDOverlayViewport(size: configuration.canvasSize(for: .standard, pixelScale: 2), pixelScale: 2)
        let state = RadialState(origin: .zero, slotCount: 8, currentSlot: slot)
        let axis = state.uniforms(metrics: .standard, selected: true, configuration: configuration, viewport: viewport, context: EffectContext(), entry: 1).sector_axis
        #expect(abs(axis.x - direction.x) < 1e-4 && abs(axis.y - direction.y) < 1e-4)
    }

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
        let displays = [DesktopFixtures.primaryDisplay, DesktopFixtures.secondaryDisplay]
        let target = CGRect(x: 1_820, y: 200, width: 500, height: 800)
        let preview = ZonePreviewSnapshot(displayID: 2, canvasBounds: target, zoneRects: [target], activeIndices: [0], displays: displays)
        let surfaces = preview.surfaces(from: CGRect(x: 1_700, y: 120, width: 10, height: 10), padding: 12)
        expectNoDifference(surfaces.map(\.0), displays.map(\.id))
        expectNoDifference(surfaces.map(\.1), [CGRect(x: 1_688, y: 108, width: 232, height: 904), CGRect(x: 1_920, y: 108, width: 412, height: 792)])
    }

    @Test(arguments: [(FocusBorderAlignment.inside, CGFloat(0), CGFloat(0)), (.center, 0, 2), (.outside, 0, 4), (.inside, 6, 18), (.center, 6, 20), (.outside, 6, 22)]) func aBorderKeepsRoomForItsGlow(
        alignment: FocusBorderAlignment, glow: CGFloat, margin: CGFloat
    ) { expectNoDifference(FocusBorderConfiguration(alignment: alignment, thickness: 4, glowRadius: glow).margin, margin) }

    @Test(arguments: FocusBorderStyle.allCases) func aBorderFinishesItsPulseWithinOneTurn(style: FocusBorderStyle) {
        let look = FocusBorderConfiguration(style: style).look
        #expect(look.rise + look.hold + look.fall <= 1)
    }

    @Test func aBorderIsDrawnInStripsThatLeaveTheMiddleOfItsWindowOut() {
        let border = FocusBorderConfiguration(thickness: 2)
        let strips = border.strips(of: CGSize(width: 800, height: 600), around: CGRect(x: 10, y: 10, width: 780, height: 580), radii: .uniform(16))
        expectNoDifference(
            strips,
            [CGRect(x: 0, y: 0, width: 800, height: 24), CGRect(x: 0, y: 576, width: 800, height: 24), CGRect(x: 0, y: 24, width: 24, height: 552), CGRect(x: 776, y: 24, width: 24, height: 552)])
        expectNoDifference(border.strips(of: CGSize(width: 40, height: 30), around: CGRect(x: 10, y: 10, width: 20, height: 10), radii: .uniform(16)), [CGRect(x: 0, y: 0, width: 40, height: 30)])
    }

    @Test(arguments: [
        (FocusBorderStyle.rotatingGradient, SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1)), (.aurora, SIMD4<Float>(0.45, 0.4125, 0.4125, 1), SIMD4<Float>(1, 0.1375, 0.1375, 1)),
        (.sheen, SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1))
    ]) func aTurningBorderHasTheColorsOfItsShader(style: FocusBorderStyle, edge: SIMD4<Float>, middle: SIMD4<Float>) {
        let tones = FocusBorderConfiguration(style: style).tones(from: SIMD4(1, 0, 0, 1), to: SIMD4(0, 0, 1, 1), samples: 2)
        let differences = [tones[0].color - edge, tones[1].color - middle, tones[2].color - edge]
        #expect(differences.allSatisfy { difference in abs(difference.min()) < 1e-5 && abs(difference.max()) < 1e-5 })
    }

    @Test(arguments: [(overlay_flags.continuous_corners, true), (overlay_flags([.continuous_corners, .reduce_motion]), false)]) func aWindowStaysInPlaceUnderReducedMotion(
        flags: overlay_flags, moves: Bool
    ) {
        let proxy = WindowProxyInstanceInput(
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600), targetBounds: CGRect(x: 480, y: 16, width: 40, height: 40), progress: 0.5, cornerRadii: .uniform(16), flags: flags)
        expectNoDifference(ProxyAnimationItem(id: 99, proxy: proxy, mode: .genie).transform != .identity, moves)
    }

    @Test func aMovingWindowIsPlacedFromTheTopLeftOfItsCanvas() {
        let proxy = WindowProxyInstanceInput(
            bounds: CGRect(x: 150, y: 800, width: 300, height: 150), targetBounds: CGRect(x: 200, y: 250, width: 100, height: 50), progress: 0.25, cornerRadii: .uniform(16))
        let placed = ProxyAnimationItem(id: 42, proxy: proxy).instance(in: CGRect(x: 100, y: 200, width: 1_000, height: 800))
        expectNoDifference(placed.bounds, CGRect(x: 50, y: 50, width: 300, height: 150))
        expectNoDifference(placed.targetBounds, CGRect(x: 100, y: 700, width: 100, height: 50))
    }

    @Test(arguments: [Float(0), 0.25, 1]) func aWindowAppearsAlongThePathItVanishesBy(progress: Float) {
        let item = { (direction: ProxyTransitionDirection, progress: Float) in
            let proxy = WindowProxyInstanceInput(
                bounds: CGRect(x: 150, y: 800, width: 300, height: 150), targetBounds: CGRect(x: 200, y: 250, width: 100, height: 50), progress: progress, cornerRadii: .uniform(16))
            return ProxyAnimationItem(id: 42, proxy: proxy, direction: direction)
        }
        let (appearing, vanishing) = (item(.appear, progress), item(.vanish, 1 - progress))
        expectNoDifference(appearing.transform, vanishing.transform)
        expectNoDifference([appearing.alpha, vanishing.alpha], [progress, progress])
    }

    @Test func desktopCaptureNormalizesOnlyIncludedWindowsInsideTheUsableDisplay() {
        let display = DesktopFixtures.secondaryDisplay
        let window = DesktopFixtures.makeWindow(id: 10, frame: CGRect(x: 2640, y: 40, width: 720, height: 860), displayID: display.id)
        let included = DesktopCaptureCandidate(id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, display: display)
        let excluded = DesktopCaptureCandidate<WindowSnapshot.ID>(id: 11, bundleID: window.bundleID, title: window.title, frame: display.bounds, display: display, isIncluded: false)
        let layout = ZoneLayout(name: "Dual", kind: .columns(count: 2))
        let capture = DesktopCaptureEditorModel(name: layout.name, displays: [display], windows: [included, excluded], activeLayout: layout)
        let expected = WorkspaceAppSnapshot(
            bundleID: window.bundleID, displayUUID: display.uuid, normalizedFrame: CGRect(x: 0.5, y: 0, width: 0.5, height: 1), zoneIndices: [1], windowTitle: window.title)
        expectNoDifference(capture.snapshot.apps, [expected])
    }

    @Test(arguments: [(0, [2: .right]), (740, [0: .left]), (1_440, [0: .left, 1: .left])] as [(Double, [Int: Direction])]) func aColumnScrolledOutOfViewPeeksAtTheEdgeItLeftBy(
        offset: Double, peeks: [Int: Direction]
    ) {
        let columns = (101...103).map { member in StripColumn(members: [member], width: .points(value: 700)) }
        let workspace = StripWorkspace(columns: columns, viewport: StripViewport(offset: offset), in: CGSize(width: 1_000, height: 800), policy: StripLayoutPolicy(gap: 16))
        expectNoDifference(Dictionary(uniqueKeysWithValues: workspace.edgePeeks().map { peek in (peek.index, peek.edge) }), peeks)
    }

    @Test(
        arguments: [
            (.left, CGRect(x: 0, y: 80, width: 4, height: 640)), (.right, CGRect(x: 996, y: 80, width: 4, height: 640)), (.up, CGRect(x: 100, y: 0, width: 800, height: 4)),
            (.down, CGRect(x: 100, y: 796, width: 800, height: 4))
        ] as [(Direction, CGRect)]) func aPeekLiesAlongItsEdgeBetweenTheMargins(edge: Direction, band: CGRect)
    { expectNoDifference(WorkspaceNavigationConfiguration(peekSize: 4, marginRatio: 0.1).band(along: edge, of: CGSize(width: 1_000, height: 800)), band) }

    @Test @MainActor func undoAndRedoStepThroughZoneEdits() {
        let (undo, first) = (UndoManager(), ZoneEditorModel(layout: ZoneLayout(name: "Undo", kind: .columns(count: 2)), referenceSize: CGSize(width: 1_000, height: 500)))
        undo.groupsByEvent = false
        let second = first.applying(.split(0, along: .vertical))
        var model = second
        undo.beginUndoGrouping()
        undo.registerUndo(of: Binding(get: { model }, set: { next in model = next }), from: first, to: second, named: "Split")
        undo.endUndoGrouping()
        undo.undo()
        expectNoDifference(model, first)
        undo.redo()
        expectNoDifference(model, second)
    }

    @Test func aStartShowsTheWindowsThatACrashLeftHiddenAndNoOther() {
        let hidden = [HiddenWindow(id: 1, pid: 70, alpha: 0.9), HiddenWindow(id: 2, pid: 70, alpha: 1), HiddenWindow(id: 3, pid: 70, alpha: 1)]
        let owners: [CGWindowID: pid_t] = [1: 70, 2: 71]
        expectNoDifference(HiddenWindow.matchingOwner(hidden) { id in owners[id] }, [hidden[0]])
    }
}
