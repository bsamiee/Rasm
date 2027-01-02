internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Interface
internal import PropertyBased
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneEditorTests {
    private static let size = CGSize(width: 1_000, height: 500)
    private static let halves = ZoneEditorModel(layout: ZoneLayout(name: "Halves", kind: .columns(count: 2)), referenceSize: size)

    private static func zones(_ model: ZoneEditorModel) -> [CGRect] { model.layout.resolved(in: CGRect(origin: .zero, size: size)).rects }

    // --- [CANVAS]

    @Test(arguments: [([], 0, [200, 400], []), ([0, 2], 0, [200], []), ([1, 2], 0, [200, 400], [0, 1]), ([0, 1, 2], 0, [0, 200, 400], [0, 1, 2])] as [(Set<Int>, Int, [CGFloat], Set<Int>)])
    func removingAZoneTakesTheSelectionItBelongsToAndLeavesOne(selection: Set<Int>, zone: Int, kept: [CGFloat], selected: Set<Int>) {
        let editor = Self.canvas([0, 200, 400].map { x in CGPoint(x: x, y: 0) }, selection: selection)
        let edited = editor.applying(editor.removal(of: zone))
        expectNoDifference(Self.origins(edited).map(\.x), kept)
        expectNoDifference(edited.selection, selected)
    }

    @Test(arguments: [(Direction.right, CGPoint(x: 11, y: 10)), (.up, CGPoint(x: 10, y: 9)), (.left, CGPoint(x: 9, y: 10)), (.down, CGPoint(x: 10, y: 11))]) func anArrowMovesTheZoneThatWay(
        direction: Direction, expected: CGPoint
    ) throws {
        let editor = Self.canvas([CGPoint(x: 10, y: 10), CGPoint(x: 300, y: 10)])
        expectNoDifference(Self.origins(editor.applying(try #require(editor.moving(0, toward: direction, by: 1)))), [expected, CGPoint(x: 300, y: 10)])
    }

    @Test(arguments: [
        (CGRect(x: 50, y: 60, width: 300, height: 200), CGRect(x: 50, y: 60, width: 300, height: 200)), (CGRect(x: 950, y: 450, width: 10, height: 10), CGRect(x: 950, y: 450, width: 40, height: 40)),
        (CGRect(x: 990, y: 490, width: 10, height: 10), CGRect(x: 960, y: 460, width: 40, height: 40))
    ]) func aZoneDrawnOnACanvasStaysOnItAndLargeEnoughToHold(drawn: CGRect, zone: CGRect) {
        var editor = Self.canvas([.zero])
        editor.metrics.minimumZoneSize = CGSize(width: 40, height: 40)
        expectNoDifference(Self.zones(editor.applying(.add(drawn))).last, zone)
    }

    private static func canvas(_ origins: [CGPoint], selection: Set<Int> = []) -> ZoneEditorModel {
        let zones = origins.map { origin in CGRect(origin: origin, size: CGSize(width: 100, height: 100)) }
        return ZoneEditorModel(layout: ZoneLayout(name: "Canvas", kind: .canvas(CanvasZoneModel(referenceSize: size, zones: zones))), referenceSize: size, selection: selection)
    }

    private static func origins(_ model: ZoneEditorModel) -> [CGPoint] { zones(model).map(\.origin) }

    // --- [GRID]

    @Test(
        arguments: [
            (.split(1, along: .horizontal), [CGRect(x: 0, y: 0, width: 500, height: 500), CGRect(x: 500, y: 0, width: 250, height: 500), CGRect(x: 750, y: 0, width: 250, height: 500)]),
            (.split(1, along: .vertical), [CGRect(x: 0, y: 0, width: 500, height: 500), CGRect(x: 500, y: 0, width: 500, height: 250), CGRect(x: 500, y: 250, width: 500, height: 250)]),
            (.moveDivider(0, along: .horizontal, to: 0.25), [CGRect(x: 0, y: 0, width: 250, height: 500), CGRect(x: 250, y: 0, width: 750, height: 500)]),
            (.merge([0, 1]), [CGRect(x: 0, y: 0, width: 1_000, height: 500)]), (.convert(to: .canvas), [CGRect(x: 0, y: 0, width: 500, height: 500), CGRect(x: 500, y: 0, width: 500, height: 500)])
        ] as [(ZoneEdit, [CGRect])]) func anEditOfAGridChangesTheZonesItNamesAlone(edit: ZoneEdit, zones: [CGRect])
    { expectNoDifference(Self.zones(Self.halves.applying(edit)), zones) }

    @Test func noEditOfAGridLeavesAHoleOrAnOverlap() async {
        await propertyCheck(
            input: zip(Gen.int(in: 0...3), Gen.int(in: 0...9), Gen.int(in: 0...100)).array(of: 0...10),
            perform: { edits in
                let edited = edits.reduce(Self.halves) { model, edit in
                    let (kind, zone, position) = edit
                    let axis = position.isMultiple(of: 2) ? LayoutAxis.horizontal : .vertical
                    return switch kind {
                    case 0, 1: model.applying(.split(zone, along: axis))
                    case 2: model.applying(.merge([zone, zone + 1]))
                    default: model.applying(.moveDivider(zone, along: axis, to: Double(position) / 100))
                    }
                }
                let zones = Self.zones(edited)
                let covered: Double = zones.reduce(0) { area, zone in area + zone.width * zone.height }
                let shared = zones.indices.flatMap { index in zones[..<index].map { zone in zone.intersection(zones[index]) } }.filter { shared in shared.width > 1e-6 && shared.height > 1e-6 }
                #expect(abs(covered - Self.size.width * Self.size.height) < 1e-3)
                expectNoDifference(shared, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [DRAFTS]

    @Test func aPreviousEditorCannotTakeTheCurrentEditorsDigit() throws(any Error) {
        let layout = ZoneLayout(name: "Split", kind: .columns(count: 2), quickHotkey: 3)
        var state = DesktopState([])
        state.run(.zones(.assign(layout: layout, surface: primarySurface)))
        state.run(.zones(.edit(surface: primarySurface)))
        let previous = try #require(state.interactionMode[case: \.zoneEditing])
        var draft = ZoneEditorModel(layout: layout, referenceSize: Self.size)
        draft.quickHotkey = 4
        _ = state.reduce(.zonesEdited(previous, draft: draft))
        state.run(.zones(.edit(surface: primarySurface)))
        let current = try #require(state.interactionMode[case: \.zoneEditing])
        draft.quickHotkey = 5
        _ = state.reduce(.zonesEdited(previous, draft: draft))
        expectNoDifference(state.interactionMode[case: \.zoneEditing]?.id, current.id)
        expectNoDifference(state.zones.quickHotkeys, [4: layout.id])
    }

    @Test func aSecondCaptureNeverShowsTheDraftOfTheFirst() {
        let captures = ["Morning", "Evening"].map { name in DesktopCaptureEditorModel<WindowSnapshot.ID>(name: name, displays: [], windows: []) }
        var draft = Draft<DesktopCaptureEditorModel<WindowSnapshot.ID>>()
        draft[of: captures[0]].name = "Renamed"
        expectNoDifference(captures.map { capture in draft[of: capture].name }, ["Renamed", "Evening"])
    }

    @Test(arguments: [([], true, [nil, 3]), ([3], true, [3, nil]), ([], false, [3, nil]), ([nil], false, [nil, nil])] as [([Int?], Bool, [Int?])]) func applyingAnEditorMovesADigitOnlyWhenOneWasChosen(
        choices: [Int?], isClaimed: Bool, digits: [Int?]
    ) throws {
        let edited = ZoneLayout(name: "Edited", kind: .columns(count: 2), quickHotkey: 3)
        let other = ZoneLayout(name: "Other", kind: .rows(count: 2), quickHotkey: isClaimed ? 3 : nil)
        var state = DesktopState([])
        state.run(.zones(.assign(layout: edited, surface: primarySurface)))
        state.run(.zones(.edit(surface: primarySurface)))
        let opening = try #require(state.interactionMode[case: \.zoneEditing])
        state.zones = state.zones.registering(other)
        var draft = ZoneEditorModel(layout: edited, referenceSize: Self.size)
        draft.name = "Renamed"
        choices.forEach { digit in draft.quickHotkey = digit }
        _ = state.reduce(.zonesEdited(opening, draft: draft))
        expectNoDifference(state.zones.layouts[edited.id]?.name, "Renamed")
        expectNoDifference([edited, other].map { layout in state.zones.layouts[layout.id]?.quickHotkey }, digits)
    }
}
