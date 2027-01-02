internal import CoreGraphics
internal import CustomDump
internal import OrderedCollections
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let rows = ["a", "b", "c", "d", "e"]

// --- [TESTS] ---------------------------------------------------------------------------

struct SelectionTests {

    // --- [CLICKS]

    @Test(
        arguments: [
            ([("b", [])], 0...Int.max, ["b"], "b"), ([("b", []), ("d", .shift)], 0...Int.max, ["b", "c", "d"], "b"), ([("b", []), ("d", .command)], 0...Int.max, ["b", "d"], "d"),
            ([("b", []), ("d", .command), ("e", [.shift, .command])], 0...Int.max, ["b", "d", "e"], "d"), ([("b", []), ("d", .command), ("d", .command)], 0...Int.max, ["b"], "b"),
            ([("b", []), ("b", .command)], 0...Int.max, [], nil), ([("b", []), ("b", .command)], 1...3, ["b"], "b"), ([("d", []), ("a", .shift)], 0...2, ["c", "d"], "d"),
            ([("b", []), ("e", .shift)], 0...2, ["b", "c"], "b"), ([("a", []), ("c", .command), ("e", .command)], 0...2, ["a", "c"], "c"), ([("b", []), ("d", .shift)], 0...1, ["d"], "d"),
            ([("b", []), ("d", .command)], 0...1, ["d"], "d"), ([("b", []), ("x", [])], 0...Int.max, ["b"], "b")
        ] as [([(String, EventModifiers)], ClosedRange<Int>, Set<String>, String?)]) func clicksChooseAsInFinder(
            clicks: [(String, EventModifiers)], count: ClosedRange<Int>, selected: Set<String>, anchor: String?
        )
    {
        var model = SelectionModel<String>(count: count)
        clicks.forEach { id, modifiers in model.select(id, in: rows, modifiers: modifiers) }
        expectNoDifference(model.ids, selected)
        expectNoDifference(model.anchor, anchor)
    }

    @Test func noClickLeavesTheRangeOfASelection() async {
        await propertyCheck(
            input: Gen.int(in: 0...19).array(of: 1...12), Gen.int(in: 0...1), Gen.int(in: 1...4),
            perform: { clicks, fewest, most in
                var model = SelectionModel<String>(count: fewest...most)
                let modifiers: [EventModifiers] = [[], .shift, .command, [.shift, .command]]
                let sizes = clicks.map { click in
                    model.select(rows[click % 5], in: rows, modifiers: modifiers[click / 5])
                    return model.ids.count
                }
                expectNoDifference(sizes.filter { !model.count.contains($0) }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(0, ["b", "d"], ["a", "b"], ["b"]), (0, ["d"], ["a", "b"], []), (1, ["d"], ["a", "b"], ["a"])] as [(Int, [String], [String], Set<String>)]) func rowsThatAreGoneLeaveTheSelection(
        fewest: Int, selected: [String], remaining: [String], expected: Set<String>
    ) {
        var model = SelectionModel(selected, count: fewest...3)
        model.keep(only: remaining)
        expectNoDifference(model.ids, expected)
    }

    @Test func allIsAsManyAsTheLimitAllows() {
        var model = SelectionModel<Int>(count: 0...3)
        model.selectAll(in: Array(1...9))
        expectNoDifference(model.ids, [1, 2, 3])
        model.replace(with: [4, 5])
        expectNoDifference(model.ids, [4, 5])
        model.clear()
        expectNoDifference(model.ids, [])
    }

    // --- [GRID]

    @Test(arguments: [(330, 3, 102, 114), (90, 1, 90, 102), (0, 1, 0, 12)] as [(CGFloat, Int, CGFloat, CGFloat)]) func aGridFitsWholeColumnsIntoItsWidth(
        width: CGFloat, columns: Int, side: CGFloat, second: CGFloat
    ) {
        let grid = GridArrangement(width: width, metrics: GridMetrics(minimumCellWidth: 96, aspectRatio: 1, spacing: 12))
        expectNoDifference(grid.columns, columns)
        expectNoDifference(grid.cell.width, side)
        expectNoDifference(grid.frame(at: columns).minY, second)
    }

    @Test(arguments: [(.leftToRight, [0, 114, 228]), (.rightToLeft, [228, 114, 0])] as [(LayoutDirection, [CGFloat])]) func theFirstTileStandsAtTheLeadingEdge(
        direction: LayoutDirection, origins: [CGFloat]
    ) {
        let grid = GridArrangement(width: 330, metrics: GridMetrics(), layoutDirection: direction)
        expectNoDifference((0..<3).map { index in grid.frame(at: index).minX }, origins)
    }

    @Test(arguments: [(.leftToRight, [0, nil, 1], [1, 4]), (.rightToLeft, [2, nil, 1], [1, 4])] as [(LayoutDirection, [Int?], [Int])]) func aGridMapsPointsAndMarqueesIgnoringGutters(
        direction: LayoutDirection, hits: [Int?], marquee: [Int]
    ) {
        let grid = GridArrangement(width: 330, metrics: GridMetrics(minimumCellWidth: 96, aspectRatio: 1, spacing: 12), layoutDirection: direction)
        let points = [CGPoint(x: 10, y: 50), CGPoint(x: 108, y: 50), CGPoint(x: 120, y: 50)]
        expectNoDifference(points.map { point in grid.indices(meeting: CGRect(origin: point, size: .zero), in: 0..<6).first }, hits)
        expectNoDifference(grid.indices(meeting: CGRect(x: 105, y: 50, width: 20, height: 80), in: 0..<6), marquee)
    }

    // --- [RECTANGLE]

    @Test(arguments: [([], ["one", "two"]), (.shift, ["one", "two", "three"]), (.command, ["two", "three"])] as [(EventModifiers, Set<String>)]) func aRectangleReplacesAddsOrToggles(
        modifiers: EventModifiers, selected: Set<String>
    ) {
        let items = [("one", 10), ("two", 40), ("three", 90)].map { id, origin in (id: id, frame: CGRect(x: origin, y: origin, width: 20, height: 20)) }
        let touched = SpatialIndex(items.map { item in (id: item.id, bounds: item.frame) }).ids(intersecting: CGRect(x: 5, y: 5, width: 45, height: 45))
        expectNoDifference(Set(["one", "three"]).selecting(touched, modifiers: modifiers), selected)
    }

    // --- [INTERACTION]

    @Test func selectionAndInputContributeIndependentStates() {
        let control = ControlState(isEnabled: false, isFocused: true, isPressed: true, selection: .mixed)
        #expect(control == [.disabled, .focused, .pressed, .mixed])
        let drag = InteractionState<String>(pointer: .dragging, selection: .selected, execution: .failed("Stopped"))
        #expect(drag.controlState == [.hovered, .pressed, .dragged, .selected, .failed])
    }

    @Test(
        arguments: [
            (InteractionState<String>(isEnabled: false, pointer: .pressed, execution: .running(progress: 0.5)), "disabled"),
            (.init(pointer: .pressed, focus: .keyboard, execution: .running(progress: 0.25)), "running"), (.init(pointer: .hovered, execution: .failed("timeout")), "failed"),
            (.init(pointer: .pressed, selection: .selected), "pressed"), (.init(pointer: .hovered, focus: .keyboard, selection: .selected), "selected and hovered"),
            (.init(focus: .accessibility), "focused"), (.init(focus: .pointer, selection: .selected), "selected"), (.init(focus: .pointer), "rest")
        ] as [(InteractionState<String>, String)]) func theLastLookWhoseStatesAllHoldIsDrawn(state: InteractionState<String>, look: String)
    {
        let looks = StateValue(
            "rest",
            [
                .focused: "focused", .hovered: "hovered", .selected: "selected", [.selected, .hovered]: "selected and hovered", .pressed: "pressed", .failed: "failed", .running: "running",
                .disabled: "disabled"
            ])
        #expect(looks[state.controlState] == look)
    }
}
