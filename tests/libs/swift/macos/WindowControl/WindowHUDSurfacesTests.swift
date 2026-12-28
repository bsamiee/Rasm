internal import Color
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

struct WindowHUDSurfacesTests {
    @Test func anArrangedWindowIsMeasuredWithinItsDisplay() {
        let item = WindowArrangementItem(id: 7, title: "Editor", frame: CGRect(x: 200, y: 100, width: 400, height: 300))
        expectNoDifference(item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600)), CGRect(x: 0.25, y: 1.0 / 6, width: 0.5, height: 0.5))
    }

    @Test func aWindowDraggedDownInQuartzMovesDownInAppKit() { expectNoDifference(CGPoint(x: 100, y: 500).moved(byQuartz: CGSize(width: 40, height: 25)), CGPoint(x: 140, y: 475)) }

    private static func regions(of group: RegionGroup) -> [SurfaceRegion] {
        switch group.outline {
        case .figures(let figures, _, _):
            figures.compactMap { figure in
                switch figure {
                case .region(let region): region
                default: nil
                }
            }
        default: []
        }
    }

    @Test(arguments: [(0, -90.0), (2, 0), (4, 90), (6, 180)]) func theMenuLightsTheSlotItRuns(slot: Int, middle: Double) throws {
        let state = RadialState(origin: .zero, slotCount: 8, currentSlot: slot)
        let looks = OverlayLooks(menu: { part, _ in part == .slot(slot, isLit: true) ? [RegionStyle(styles: [.fill(.white)])] : [] })
        let lit = state.groups(in: CGSize(width: 240, height: 240), metrics: .standard, RadialMenuConfiguration(), looks: looks).flatMap(Self.regions)
        expectNoDifference(lit.count, 1)
        #expect(try abs(#require(lit.first?.arc).middle.degrees - middle) < 1e-9)
    }

    @Test func aGapPartsTheRingIntoItsSlots() {
        var configuration = RadialMenuConfiguration()
        let looks = OverlayLooks(menu: { part, _ in part == .ring ? [RegionStyle(styles: [.fill(.white)])] : [] })
        let pieces = { (configuration: RadialMenuConfiguration) in
            RadialState(origin: .zero, slotCount: 4).groups(in: CGSize(width: 240, height: 240), metrics: .standard, configuration, looks: looks).flatMap(Self.regions)
        }
        expectNoDifference(pieces(configuration).map { piece in piece.arc == nil }, [true])
        configuration.slotGap = 6
        let parted = pieces(configuration)
        expectNoDifference(parted.count, 4)
        #expect(parted.allSatisfy { piece in piece.arc.map { arc in arc.width.degrees < 90 && arc.width.degrees > 80 } ?? false })
    }

    @Test func aPreviewRunsItsSpannedZonesTogetherAndLeavesTheOthersApart() {
        let zones = [0, 416, 832].map { x in CGRect(x: x, y: 0, width: 400, height: 800) }
        let bounds = CGRect(x: 0, y: 0, width: 1_232, height: 800)
        let preview = ZonePreviewSnapshot(displayID: 1, canvasBounds: bounds, zoneRects: zones, activeIndices: [2], spannedIndices: [0, 1])
        let looks = OverlayLooks(zone: { _, _ in [RegionStyle(styles: [.fill(.white)])] })
        let groups = preview.groups(placing: preview.target, in: bounds, ZonePreviewConfiguration(), looks: looks)
        expectNoDifference(groups.map { group in Self.regions(of: group).count }, [1, 2])
        expectNoDifference(groups.map(\.frame), [zones[2], zones[0].union(zones[1])])
    }

    @Test(arguments: [(CGPoint(x: 200, y: 10), Direction.up), (CGPoint(x: 390, y: 100), .right), (CGPoint(x: 200, y: 190), .down), (CGPoint(x: 10, y: 100), .left), (CGPoint(x: 200, y: 100), nil)] as [(CGPoint, Direction?)])
    func aDropTargetMarksThePartUnderThePointer(point: CGPoint, edge: Direction?) {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let target = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: bounds), at: point, using: .default)
        let sides = target.sides(inset: 0, radii: .zero, placed: .identity)
        expectNoDifference(sides.filter(\.isChosen).map(\.edge), [edge])
        #expect(abs(sides.compactMap(\.region.arc).reduce(0) { total, arc in total + arc.width.degrees } - 360) < 1e-9)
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

    private static let bordered = DesktopFixtures.makeWindow(id: 9, frame: CGRect(x: 100, y: 100, width: 400, height: 200), displayID: DesktopFixtures.primaryDisplay.id)

    private static func lines(_ configuration: FocusBorderConfiguration) -> [RegionLine] { configuration.standardLook(of: bordered).flatMap(\.styles).compactMap(\.line) }

    @Test(arguments: [(FocusBorderAlignment.inside, CGFloat(0), CGFloat(0)), (.center, 0, 2), (.outside, 0, 4), (.inside, 6, 18), (.center, 6, 20), (.outside, 6, 22)]) func aBorderKeepsRoomForItsGlow(
        alignment: FocusBorderAlignment, glow: CGFloat, margin: CGFloat
    ) throws {
        let drawing = try #require(FocusBorderConfiguration(alignment: alignment, thickness: 4, glowRadius: glow).drawing(around: Self.bordered))
        expectNoDifference(drawing.canvas, Self.bordered.frame.insetBy(dx: -margin - 2, dy: -margin - 2))
        expectNoDifference(drawing.region.frame.size, Self.bordered.frame.size)
    }

    @Test(arguments: FocusBorderStyle.allCases) func aBorderFinishesItsPulseWithinOneTurn(style: FocusBorderStyle) {
        #expect(Self.lines(FocusBorderConfiguration(style: style)).allSatisfy { line in line.line.wave.pulse.rise + line.line.wave.pulse.hold + line.line.wave.pulse.fall <= 1 })
    }

    @Test(arguments: FocusBorderStyle.allCases) func aRampColorsEveryBorder(style: FocusBorderStyle) throws {
        let ramp = ColorGradient(colors: [SIMD3(1, 0, 0), SIMD3(0, 1, 0)].map { color in PerceptualColor(gamut: .displayP3, linear: color) })
        let line = try #require(Self.lines(FocusBorderConfiguration(style: style, colorRamp: ramp)).first)
        expectNoDifference(line.colors, ramp)
        let pulse = line.line.wave.pulse
        #expect(line.line.standing == 1 || pulse.rise + pulse.fall > 0)
    }

    @Test func aRailRunsAlongItsShareOfItsSide() {
        let outline = OverlayOutline(size: CGSize(width: 400, height: 200), radii: .zero)
        let (tabs, stack) = (outline.part(of: .top, over: 100...300), outline.part(of: .leading, over: 0...200))
        #expect(abs(tabs.x - 11.0 / 12) < 1e-5 && abs(tabs.y - 1.0 / 6) < 1e-5)
        #expect(abs(stack.x - 2.0 / 3) < 1e-5 && abs(stack.y - 1.0 / 6) < 1e-5)
        let grouped = FocusBorderConfiguration(secondaryColor: PerceptualColor(gamut: .displayP3, linear: SIMD3(0, 0, 1)), tabbedRail: true, stackedRail: true, railSpan: 0.5)
        expectNoDifference(Self.lines(grouped).dropFirst().count, 2)
    }

    private static let move = WindowMove(
        window: HiddenWindow(id: 42, pid: 70, alpha: 0.75, connection: 8), from: CGRect(x: -150, y: 250, width: 300, height: 150), to: CGRect(x: -100, y: 900, width: 150, height: 75),
        cornerRadii: .uniform(16))

    @Test func aWindowGrowsAndTravelsInEqualShares() { expectNoDifference(Self.move.transform(at: 0.5), CGAffineTransform(a: 0.75, b: 0, c: 0, d: 0.75, tx: -12.5, ty: 306.25)) }

    @Test(arguments: [(0, CGRect(x: 50, y: 50, width: 300, height: 150)), (0.5, CGRect(x: 75, y: 375, width: 225, height: 112.5)), (1, CGRect(x: 100, y: 700, width: 150, height: 75))] as [(Double, CGRect)])
    func aMovingWindowIsDrawnOnceOnItsWay(progress: Double, frame: CGRect) {
        let travel = Self.move.travel(in: CGRect(x: -200, y: 200, width: 1_000, height: 800))
        let groups = travel.groups(showing: nil, at: progress, as: .card, .standard, opacity: 0.75)
        expectNoDifference(groups.map(\.frame), [frame])
        expectNoDifference(groups.map(\.opacity), [0.75])
    }

    @Test(arguments: [(0, 0.0, 1.0), (0.25, 0, 0.5), (0.75, 1, 0.5), (1, 1, 1)] as [(Double, Double, Double)]) func aWindowFadesFromPlaceToPlaceUnderReducedMotion(progress: Double, place: Double, opacity: Double) {
        let travel = Self.move.travel(in: .zero)
        let groups = travel.groups(showing: nil, at: progress, as: .genie, .standard, moves: false)
        expectNoDifference(groups.map(\.frame), [travel.frame(at: place)])
        expectNoDifference(groups.map(\.opacity), [opacity])
    }

    @Test(arguments: [(CGPoint(x: 0, y: 300), SwiftUI.Edge.bottom), (CGPoint(x: 0, y: -300), .top), (CGPoint(x: 300, y: 0), .trailing), (CGPoint(x: -300, y: 0), .leading)]) func aWindowLeavesBySideOfItsTarget(
        way: CGPoint, edge: SwiftUI.Edge
    ) {
        let from = CGRect(x: 0, y: 0, width: 200, height: 200)
        expectNoDifference(WindowTravel(from: from, to: from.offsetBy(dx: way.x, dy: way.y)).edge, edge)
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

    @Test func recoveryDistinguishesAnUnreadableOwnerFromAReplacement() {
        let owners: [WindowRecord?] = [
            WindowRecord(id: 42, ownerPID: 70, bounds: .zero, ownerConnection: 8), WindowRecord(id: 42, ownerPID: 71, bounds: .zero, ownerConnection: 8),
            WindowRecord(id: 42, ownerPID: 70, bounds: .zero, ownerConnection: 9), WindowRecord(id: 42, ownerPID: 70, bounds: .zero), nil
        ]
        expectNoDifference(owners.map(Self.move.window.conflict(with:)), [nil, .noSuchProcess, .noSuchProcess, .unanswered, .noSuchProcess])
    }
}
