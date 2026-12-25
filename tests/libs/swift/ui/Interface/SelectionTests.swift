internal import CoreGraphics
internal import CustomDump
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let rows = ["a", "b", "c", "d", "e"]

private struct Click: Sendable, CustomTestStringConvertible {
    let id: String
    var modifiers: EventModifiers = []
    var testDescription: String { "\(modifiers.contains(.shift) ? "shift " : "")\(modifiers.contains(.command) ? "command " : "")\(id)" }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SelectionTests {

    // --- [CLICKS]

    @MainActor
    @Test(
        arguments: [
            ([Click(id: "b"), Click(id: "e", modifiers: .shift)], ["b", "c", "d", "e"], "b"), ([Click(id: "d"), Click(id: "b", modifiers: .shift)], ["b", "c", "d"], "d"),
            ([Click(id: "b"), Click(id: "d", modifiers: .shift), Click(id: "a", modifiers: .shift)], ["a", "b"], "b"), ([Click(id: "a"), Click(id: "c", modifiers: .command)], ["a", "c"], "c"),
            ([Click(id: "a"), Click(id: "c", modifiers: .command), Click(id: "e", modifiers: [.shift, .command])], ["a", "c", "d", "e"], "c"),
            ([Click(id: "a"), Click(id: "c", modifiers: .command), Click(id: "c", modifiers: .command)], ["a"], "a"), ([Click(id: "a"), Click(id: "a", modifiers: .command)], [], nil),
            ([Click(id: "a"), Click(id: "z")], ["a"], "a")
        ] as [([Click], Set<String>, String?)]) func clicksSelectWhatFinderSelects(clicks: [Click], selected: Set<String>, anchor: String?)
    {
        let model = SelectionModel<String>()
        clicks.forEach { click in model.handleClick(on: click.id, in: rows, modifiers: click.modifiers) }
        expectNoDifference(model.selectedIDs, selected)
        expectNoDifference(model.anchorID, anchor)
    }

    @MainActor @Test(arguments: [("d", "a", ["c", "d"]), ("b", "e", ["b", "c"])] as [(String, String, Set<String>)]) func aRangePastTheLimitKeepsTheRowsNextToItsStart(
        first: String, last: String, selected: Set<String>
    ) {
        let model = SelectionModel<String>(selectionLimit: 2)
        model.handleClick(on: first, in: rows)
        model.handleClick(on: last, in: rows, modifiers: .shift)
        expectNoDifference(model.selectedIDs, selected)
    }

    @MainActor @Test func noClickPassesTheLimitOrEmptiesASelectionThatMustHoldOne() async {
        await propertyCheck(
            input: Gen.int(in: 0...19).array(of: 1...12), Gen.int(in: 1...4), Gen.bool, Gen.bool,
            perform: { clicks, limit, takesMany, takesNone in
                let model = SelectionModel<String>(selectionLimit: limit, allowsMultipleSelection: takesMany, allowsEmptySelection: takesNone)
                let modifiers: [EventModifiers] = [[], .shift, .command, [.shift, .command]]
                let sizes = clicks.map { click in
                    model.handleClick(on: rows[click % 5], in: rows, modifiers: modifiers[click / 5])
                    return model.selectedIDs.count
                }
                expectNoDifference(sizes.filter { size in size > (takesMany ? limit : 1) || size == 0 && !takesNone }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @MainActor @Test(arguments: [(true, SelectionClickDisposition.activate, ["b"]), (false, .ignore, [])] as [(Bool, SelectionClickDisposition, Set<String>)])
    func aDoubleClickInAWindowBehindOnlyBringsItForward(isActive: Bool, disposition: SelectionClickDisposition, selected: Set<String>) {
        let model = SelectionModel<String>()
        expectNoDifference(model.handleClick(on: "b", in: rows, isWindowActive: isActive, clickCount: 2), disposition)
        expectNoDifference(model.selectedIDs, selected)
    }

    @MainActor @Test(arguments: [(true, ["b", "d"], ["a", "b"], ["b"]), (true, ["d"], ["a", "b"], []), (false, ["d"], ["a", "b"], ["a"])] as [(Bool, [String], [String], Set<String>)])
    func rowsThatAreGoneLeaveTheSelection(takesNone: Bool, selected: [String], remaining: [String], expected: Set<String>) {
        let model = SelectionModel<String>(selectedIDs: selected, allowsEmptySelection: takesNone)
        model.reconcile(validIDs: remaining)
        expectNoDifference(model.selectedIDs, expected)
    }

    // --- [RECTANGLE]

    @Test(arguments: [([], ["one", "two"]), (.shift, ["one", "two", "three"]), (.command, ["two", "three"])] as [(EventModifiers, Set<String>)]) func aRectangleDrawnUpwardReplacesAddsOrToggles(
        modifiers: EventModifiers, selected: Set<String>
    ) {
        let items = [("one", 10), ("two", 40), ("three", 90)].map { id, origin in (id: id, frame: CGRect(x: origin, y: origin, width: 20, height: 20)) }
        let marquee = MarqueeState<String>(origin: CGPoint(x: 50, y: 50), current: CGPoint(x: 5, y: 5), baselineSelection: ["one", "three"], modifiers: modifiers)
        expectNoDifference(marquee.resolvedSelection(in: items), selected)
        expectNoDifference(marquee.resolvedSelection(in: SpatialIndex(items.map { item in (id: item.id, bounds: item.frame) })), selected)
    }

    // --- [STATE]

    @Test(
        arguments: [
            (InteractionState<String>(isEnabled: false, pointer: .pressed, execution: .running(progress: 0.5)), .disabled),
            (.init(pointer: .pressed, focus: .keyboard, execution: .running(progress: 0.25)), .loading), (.init(pointer: .hovered, execution: .failed("timeout")), .failed),
            (.init(pointer: .dragging, focus: .keyboard, selection: .selected), .dragging), (.init(pointer: .hovered, focus: .keyboard, selection: .selected, execution: .succeeded), .hovered),
            (.init(focus: .accessibility, selection: .selected), .focused), (.init(focus: .pointer, selection: .selected), .selected), (.init(focus: .pointer, selection: .mixed), .idle)
        ] as [(InteractionState<String>, VisualPhase)]) func theStateAPersonHasToKnowFirstIsDrawn(state: InteractionState<String>, phase: VisualPhase)
    { expectNoDifference(state.visualPhase, phase) }
}
