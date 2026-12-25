internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Testing

@testable internal import WindowControl

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ZoneEditorMode {
    fileprivate var grid: GridZoneModel? {
        switch self {
        case .grid(let grid): grid
        case .canvas: nil
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneEditorTests {
    private static let size = CGSize(width: 1_000, height: 500)

    private static func canvas(_ origins: [CGPoint], selection: Set<Int> = []) -> ZoneEditorModel {
        let zones = origins.map { origin in CGRect(origin: origin, size: CGSize(width: 100, height: 100)) }
        return ZoneEditorModel(layout: ZoneLayout(name: "Canvas", kind: .canvas(CanvasZoneModel(referenceSize: size, zones: zones))), referenceSize: size, selection: selection)
    }

    private static func origins(_ model: ZoneEditorModel) -> [CGPoint] { model.layout.resolvedZoneRects(in: CGRect(origin: .zero, size: size)).map(\.origin) }

    @Test(arguments: [([], 0, [200, 400], []), ([0, 2], 0, [200], []), ([1, 2], 0, [200, 400], [0, 1]), ([0, 1, 2], 0, [0, 200, 400], [0, 1, 2])] as [(Set<Int>, Int, [CGFloat], Set<Int>)])
    func removingAZoneTakesTheSelectionItBelongsToAndLeavesOne(selection: Set<Int>, zone: Int, kept: [CGFloat], selected: Set<Int>) {
        let editor = Self.canvas([0, 200, 400].map { x in CGPoint(x: x, y: 0) }, selection: selection)
        let edited = editor.applying(editor.removal(of: zone))
        expectNoDifference(Self.origins(edited).map(\.x), kept)
        expectNoDifference(edited.selection, selected)
    }

    @Test(arguments: [(DisplayDirection.right, CGPoint(x: 11, y: 10)), (.up, CGPoint(x: 10, y: 9)), (.left, CGPoint(x: 9, y: 10)), (.down, CGPoint(x: 10, y: 11))]) func anArrowMovesTheZoneThatWay(
        direction: DisplayDirection, expected: CGPoint
    ) throws {
        let editor = Self.canvas([CGPoint(x: 10, y: 10), CGPoint(x: 300, y: 10)])
        expectNoDifference(Self.origins(editor.applying(try #require(editor.moving(0, toward: direction, by: 1)))), [expected, CGPoint(x: 300, y: 10)])
    }

    @Test func aSecondCaptureNeverShowsTheDraftOfTheFirst() {
        let captures = ["Morning", "Evening"].map { name in DesktopCaptureEditorModel<WindowSnapshot.ID>(name: name, displays: [], windows: []) }
        var draft = Draft<DesktopCaptureEditorModel<WindowSnapshot.ID>>()
        draft[of: captures[0]].name = "Renamed"
        expectNoDifference(captures.map { capture in draft[of: capture].name }, ["Renamed", "Evening"])
    }

    @Test func zoneGridSplitsMovesAndMergesPreserveCellMembership() throws {
        let initialGrid = GridZoneModel(rowsPercents: [1], columnsPercents: [0.5, 0.5], cellChildMap: [[0, 1]])
        let editor = ZoneEditorModel(layout: ZoneLayout(name: "Split Test", kind: .grid(initialGrid)), referenceSize: CGSize(width: 1200, height: 800))

        let splitRight = editor.applying(.split(1, along: .horizontal))
        let gridAfterVertical = try #require(splitRight.mode.grid)
        expectNoDifference(gridAfterVertical.columns, 3)
        expectNoDifference(gridAfterVertical.cellChildMap, [[0, 1, 2]])

        let splitHorizontal = splitRight.applying(.split(1, along: .vertical))
        let gridAfterHorizontal = try #require(splitHorizontal.mode.grid)
        expectNoDifference(gridAfterHorizontal.rows, 2)
        expectNoDifference(gridAfterHorizontal.cellChildMap.flatMap(\.self).max(), 3)

        let movedDivider = splitRight.applying(.moveDivider(0, along: .horizontal, to: 0.25))
        let movedGrid = try #require(movedDivider.mode.grid)
        expectNoDifference(movedGrid.columnsPercents.first, 0.25)

        let merged = splitRight.applying(.merge([1, 2]))
        expectNoDifference(try #require(merged.mode.grid).cellChildMap, [[0, 1, 1]])

        let canvas = merged.applying(.convert(to: .canvas)).applying(.add(CGRect(x: 50, y: 50, width: 300, height: 200)))
        expectNoDifference(canvas.layout.resolvedZoneRects(in: CGRect(origin: .zero, size: editor.referenceSize)).count, 3)
    }
}
