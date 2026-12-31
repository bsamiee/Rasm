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

    @Test(arguments: [["red", "plain", "blue"], ["red", "blue"], ["blue"]]) func aGroupRecordsItsFirstChangeOnce(samples: [String]) {
        let opening = History<String>.Group("tint", in: History("plain"))
        var history = samples.reduce(opening) { group, sample in group.accepting(group.taking(sample)) }.accepted
        #expect(history.current == "blue")
        #expect(!history.canRedo)
        history.undo()
        #expect(history.current == "plain")
        #expect(!history.canUndo)
        #expect(history.canRedo)
        history.redo()
        #expect(history.current == "blue")
    }

    @Test(arguments: [false, true]) func returningToTheOpeningPreservesItsNeighborsAndTheNewSpelling(undone: Bool) {
        let spelling = "cafe\u{301}"
        var latest = History("café", limit: 1)
        latest.commit("later")
        var earlier = latest
        earlier.undo()
        let opening = undone ? earlier : latest
        let group = History.Group("source", in: opening)
        let returned = undone ? spelling : opening.current
        let original = group.taking(returned)
        let edited = group.accepting(group.taking("draft")).taking(returned)
        [original, edited].forEach { history in
            #expect(history == opening)
            #expect(history.current.utf8.elementsEqual(returned.utf8))
        }
    }

    @Test func mappingCoalescesEqualNeighborsInBothDirections() {
        var history = History(9)
        [10, 12, 20, 21, 30].forEach { history.commit($0) }
        (0..<3).forEach { _ in history.undo() }
        history.commit(12)
        var expected = History(0)
        [1, 2, 3].forEach { expected.commit($0) }
        expected.undo()
        expected.undo()
        #expect(history.mapping { $0 / 10 } == expected)
    }
}
