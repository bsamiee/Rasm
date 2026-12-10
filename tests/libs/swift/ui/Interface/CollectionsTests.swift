internal import AppKit
internal import CustomDump
internal import Foundation
internal import Interaction
internal import Interface
internal import OrderedCollections
internal import SnapshotTestSupport
internal import SnapshotTesting
internal import SwiftUI
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private struct SampleCard: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
}

private struct ListItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    let keywords: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct CollectionsTests {
    @Test
    func boardSnapshotRejectsDuplicateColumnsAndCards() {
        let duplicateColumns = BoardSnapshot([
            BoardColumn(id: "todo", title: Text(verbatim: "To Do"), cards: [SampleCard(id: 1, title: "A")]),
            BoardColumn(id: "todo", title: Text(verbatim: "Duplicate"), cards: [SampleCard(id: 2, title: "B")]),
        ])
        let duplicateCards = BoardSnapshot([
            BoardColumn(id: "todo", title: Text(verbatim: "To Do"), cards: [SampleCard(id: 1, title: "A")]),
            BoardColumn(id: "done", title: Text(verbatim: "Done"), cards: [SampleCard(id: 1, title: "A Copy")]),
        ])
        let duplicateColumnsNil = duplicateColumns == nil
        let duplicateCardsNil = duplicateCards == nil
        #expect(duplicateColumnsNil)
        #expect(duplicateCardsNil)
    }

    @Test
    func boardSnapshotPlansAndAppliesIntraAndCrossColumnMoves() throws {
        let initial = try #require(
            BoardSnapshot([
                BoardColumn(
                    id: "todo",
                    title: Text(verbatim: "To Do"),
                    cards: [
                        SampleCard(id: 1, title: "One"),
                        SampleCard(id: 2, title: "Two"),
                        SampleCard(id: 3, title: "Three"),
                    ],
                ),
                BoardColumn(
                    id: "doing",
                    title: Text(verbatim: "Doing"),
                    cards: [SampleCard(id: 4, title: "Four")],
                ),
                BoardColumn(
                    id: "done",
                    title: Text(verbatim: "Done"),
                    cards: [],
                ),
            ])
        )

        let upFromTop = initial.destination(.up, for: 1)
        let downFromOne = try #require(initial.destination(.down, for: 1))
        let moveDownPlan = try #require(initial.plan([1], to: downFromOne))
        let afterDown = initial.applying(moveDownPlan)
        let todoOrderAfterDown = afterDown.columnsByID["todo"]?.cards.map(\.id)

        let nextFromTwo = try #require(afterDown.destination(.next, for: 2))
        let vetoed = afterDown.plan([2], to: nextFromTwo) { _, _, target in target != "doing" }
        let crossPlan = try #require(afterDown.plan([2, 1], to: ReorderDifference<Int, String>.Destination(position: .end, collectionID: "done")))
        let afterCross = afterDown.applying(crossPlan)
        let doneOrder = afterCross.columnsByID["done"]?.cards.map(\.id)
        let todoOrderAfterCross = afterCross.columnsByID["todo"]?.cards.map(\.id)

        let noopPlan = try #require(
            afterCross.plan(
                [2],
                to: ReorderDifference<Int, String>.Destination(position: .before(1), collectionID: "done"),
            )
        )
        let selfAnchorRejected = afterCross.plan(
            [2],
            to: ReorderDifference<Int, String>.Destination(position: .before(2), collectionID: "done"),
        )
        let duplicateSourceRejected = afterCross.plan(
            [2, 2],
            to: ReorderDifference<Int, String>.Destination(position: .end, collectionID: "doing"),
        )

        expectNoDifference(upFromTop, nil)
        #expect(moveDownPlan.changesOrder)
        expectNoDifference(todoOrderAfterDown, [2, 1, 3])
        expectNoDifference(vetoed, nil)
        expectNoDifference(doneOrder, [2, 1])
        expectNoDifference(todoOrderAfterCross, [3])
        expectNoDifference(afterCross.columnID(containing: 2), "done")
        expectNoDifference(afterCross.cardLocations[1], BoardSnapshot<String, SampleCard>.Location(column: 2, row: 1))
        #expect(!afterCross.isEmptyColumn("done"))
        #expect(!noopPlan.changesOrder)
        expectNoDifference(selfAnchorRejected, nil)
        expectNoDifference(duplicateSourceRejected, nil)
    }

    struct PageWindowCase: Sendable {
        let page: Int
        let count: Int
        let size: Int
        let expectedPage: Int
        let expectedCount: Int
        let expectedRange: Range<Int>
    }

    private static let pageWindowCases: [PageWindowCase] = [
        PageWindowCase(page: 1, count: 0, size: 10, expectedPage: 1, expectedCount: 0, expectedRange: 0..<0),
        PageWindowCase(page: 0, count: 25, size: 10, expectedPage: 1, expectedCount: 3, expectedRange: 0..<10),
        PageWindowCase(page: 2, count: 25, size: 10, expectedPage: 2, expectedCount: 3, expectedRange: 10..<20),
        PageWindowCase(page: 9, count: 25, size: 10, expectedPage: 3, expectedCount: 3, expectedRange: 20..<25),
        PageWindowCase(page: 2, count: 3, size: 0, expectedPage: 2, expectedCount: 3, expectedRange: 1..<2),
    ]

    @Test(arguments: pageWindowCases)
    func pageWindowClampsPageAndComputesIndices(_ sample: PageWindowCase) {
        let window = PageWindow(page: sample.page, itemCount: sample.count, pageSize: sample.size)
        expectNoDifference(window.page, sample.expectedPage)
        expectNoDifference(window.pageCount, sample.expectedCount)
        expectNoDifference(window.itemIndices, sample.expectedRange)
    }

    @MainActor
    @Test
    func selectableListRendersFilteredAndEmptyStatesHeadlessly() {
        let items = [
            ListItem(id: "alpha", title: "Alpha", subtitle: "First item", keywords: ["primary"]),
            ListItem(id: "beta", title: "Beta", subtitle: "Second item", keywords: ["secondary"]),
            ListItem(id: "gamma", title: "Gamma", subtitle: nil, keywords: ["tertiary"]),
        ]
        let model = SelectionModel<String>(
            selectedIDs: ["alpha"],
            allowsMultipleSelection: false,
            allowsEmptySelection: false,
        )

        let populatedView = SelectableList(
            items,
            selectionModel: model,
            query: "bet",
            candidate: { item in SearchableCandidate(title: item.title, keywords: item.keywords, subtitle: item.subtitle) },
            maxFittedHeight: 200,
        ) { item, isSelected, isHighlighted in
            CollectionRow(
                Text(verbatim: item.title),
                subtitle: item.subtitle.map { text in Text(verbatim: text) },
                isSelected: isSelected,
                isHighlighted: isHighlighted,
            )
        }

        let emptyView = SelectableList(
            items,
            selectionModel: SelectionModel<String>(),
            query: "zzzz-no-match",
            candidate: { item in SearchableCandidate(title: item.title, keywords: item.keywords, subtitle: item.subtitle) },
        ) { item, isSelected, isHighlighted in
            CollectionRow(Text(verbatim: item.title), isSelected: isSelected, isHighlighted: isHighlighted)
        }

        let environment = ViewSnapshotEnvironment.deterministic
        let populatedImage = environment.renderImage(of: populatedView, layout: .fixed(width: 280, height: 180))
        let emptyDescription = environment.subtreeDescription(of: emptyView, layout: .fixed(width: 280, height: 180))

        expectNoDifference(populatedImage.size, CGSize(width: 280, height: 180))
        #expect(!emptyDescription.isEmpty)
        #expect(model.isSelected("alpha"))
    }
}
