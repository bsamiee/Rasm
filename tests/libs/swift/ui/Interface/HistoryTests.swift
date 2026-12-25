internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct HistoryTests {
    @Test func keepsAsManyStepsAsItsLimitAndDropsWhatWasUndoneOnceSomethingNewHappens() {
        var history = History(0, limit: 2)
        [1, 1, 2, 3].forEach { history.commit($0) }
        let undone = (0..<3).map { _ in history.undo() ? history.current : nil }
        expectNoDifference(undone, [2, 1, nil])
        history.redo()
        history.commit(7)
        #expect(!history.canRedo)
        history.undo()
        #expect(history.current == 2)
    }

    @Test func anAmendedValueIsNoStepOfItsOwn() {
        var history = History("a")
        history.commit("b")
        history.amend("c")
        history.undo()
        #expect(history.current == "a")
        history.redo()
        #expect(history.current == "c")
    }

    @Test func stepsThatNoLongerDifferAreLeftOut() {
        var history = History(1)
        [2, 13, 14].forEach { history.commit($0) }
        var tens = history.mapping { $0 / 10 }
        let undone = (0..<2).map { _ in tens.undo() ? tens.current : nil }
        expectNoDifference(undone, [0, nil])
    }
}
