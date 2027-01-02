internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Item: Identifiable, Equatable, Sendable { let id: Int }

private struct Node: Identifiable, Equatable, Sendable, ExpressibleByStringLiteral {
    let id: String
    var children: [Node]?

    init(_ id: String, _ children: [Node]? = nil) { (self.id, self.children) = (id, children) }
    init(stringLiteral id: String) { self.init(id) }
}

private let tree: [Node] = [Node("a", ["b", Node("c", ["d"])]), Node("e", []), "f"]

extension Board where ID == String, Card == Item {
    fileprivate init?(_ rows: [(String, [Int])] = [("todo", [1, 2, 3]), ("doing", [4]), ("done", [])], capacity: Int? = nil) {
        self.init(rows.map { id, cards in BoardColumn(id: id, title: "\(id)", cards: cards.map(Item.init), capacity: capacity) })
    }

    fileprivate var cardIDs: [[Int]] { columns.map { $0.cards.map(\.id) } }
}

private func shape(_ nodes: [Node]?) -> String? { nodes.map { nodes in nodes.map { node in node.id + (shape(node.children).map { "(\($0))" } ?? "") }.joined(separator: " ") } }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [REORDERING]

struct BoardTests {
    @Test(arguments: [[("todo", [1]), ("todo", [2])], [("todo", [1]), ("done", [1])], [("todo", [1, 1])]]) func refusesARepeatedColumnOrCard(columns: [(String, [Int])]) {
        #expect(Board(columns) == nil)
    }

    @Test(
        arguments: [
            ([3, 1], "todo", 2, [[1, 3, 2], [4], []]), ([1, 3], "doing", 4, [[2], [1, 3, 4], []]), ([2], "done", nil, [[1, 3], [4], [2]]), ([2], "todo", nil, [[1, 3, 2], [4], []]),
            ([4], "doing", nil, [[1, 2, 3], [4], []]), ([1, 2], "todo", 2, nil), ([9], "todo", nil, nil), ([], "todo", nil, nil), ([1], "lost", nil, nil), ([1], "done", 4, nil)
        ] as [([Int], String, Int?, [[Int]]?)]) func movesCardsTogetherInTheirOrder(ids: [Int], column: String, anchor: Int?, expected: [[Int]]?) throws
    {
        let start = try #require(Board())
        let destination = ReorderDifference<Int, String>.Destination(position: anchor.map { .before($0) } ?? .end, collectionID: column)
        let moved = start.moving(ids, to: destination)
        expectNoDifference(moved?.cardIDs, expected)
        #expect(start.canMove(ids, to: destination) == (expected != nil))
        let located = moved.map { moved in moved.columns.allSatisfy { column in column.cards.allSatisfy { card in moved.column(of: card.id)?.id == column.id && moved[card.id] == card } } }
        #expect(located != false)
    }

    @Test func aFullColumnTakesNoCardAndStillReordersItsOwn() throws {
        let full = try #require(Board([("todo", [1, 2, 3]), ("doing", [4, 5]), ("done", [6])], capacity: 2))
        expectNoDifference(full.moving([6], to: .init(position: .end, collectionID: "doing"))?.cardIDs, nil)
        expectNoDifference(full.moving([4], to: .init(position: .end, collectionID: "done"))?.cardIDs, [[1, 2, 3], [5], [6, 4]])
        expectNoDifference(full.moving([1], to: .init(position: .end, collectionID: "todo"))?.cardIDs, [[2, 3, 1], [4, 5], [6]])
    }

    @Test(arguments: [([1], [.bottom, .trailing]), ([1, 2], [.bottom])] as [(Set<Int>, [Edge])]) func aGroupIsOfferedOnlyWhereAllOfItFits(group: Set<Int>, edges: [Edge]) throws {
        let start = try #require(Board([("todo", [1, 2, 3]), ("doing", [4])], capacity: 2))
        expectNoDifference(start.steps(for: group, from: 1, allows: { _, _, _ in true }).map(\.edge), edges)
    }

    @Test func offersOnlyStepsThatChangeTheBoard() async throws {
        let pair = try #require(Board([("todo", [1, 2])]))
        let down = try #require(pair.steps(for: 1).first { $0.edge == .bottom })
        #expect(pair.moving([1], to: down.destination)?.cardIDs == [[2, 1]])

        let rows = 0...4
        let columns = 1...4
        await propertyCheck(
            input: Gen.int(in: rows).array(of: columns), Gen.int(in: rows).optional(), Gen.int(in: 0..<(rows.upperBound * columns.upperBound)),
            perform: { sizes, capacity, pick in
                let ranges = sizes.reductions(0, +).adjacentPairs()
                let entries = ranges.enumerated().map { index, ends in ("\(index)", Array(ends.0..<ends.1)) }
                let start = try #require(Board(entries, capacity: capacity))
                let id = pick % max(1, sizes.reduce(0, +))
                let outcomes = start.steps(for: id).map { step in start.moving([id], to: step.destination)?.cardIDs }
                #expect(!outcomes.contains(nil))
                #expect(!outcomes.contains(entries.map(\.1)))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(0, 0, 1), (0, 1, 2), (0, 2, 2), (1, 0, 1), (2, 5, 4)]) func theFocusOfADeletedCardGoesToItsNeighbor(column: Int, row: Int, neighbor: Int) throws {
        let board = try #require(Board([("todo", [1, 2]), ("doing", []), ("done", [3, 4])]))
        #expect(board.card(nearest: .init(column: column, row: row)) == neighbor)
    }

    @Test(arguments: [(-20, nil), (-5, "todo"), (0, "todo"), (100, "todo"), (104, "todo"), (106, "doing"), (214, "doing"), (216, nil), (.infinity, nil), (.nan, nil)] as [(CGFloat, String?)])
    func aPointOverTheBoardNamesItsColumn(leading: CGFloat, column: String?) throws {
        let board = try #require(Board([("todo", [1]), ("doing", [])]))
        #expect(board.column(at: leading, width: 100, spacing: 10)?.id == column)
    }

    @Test(arguments: [("doing", 4, [[1, 2, 3], [7, 8, 4], []]), ("done", nil, [[1, 2, 3], [4], [7, 8]]), ("todo", nil, nil), ("lost", nil, nil)] as [(String, Int?, [[Int]]?)])
    func pastedCardsArriveWhereTheyAreDroppedOrNotAtAll(column: String, anchor: Int?, expected: [[Int]]?) throws {
        let start = try #require(Board(capacity: 3))
        let destination = ReorderDifference<Int, String>.Destination(position: anchor.map { .before($0) } ?? .end, collectionID: column)
        expectNoDifference(start.inserting([Item(id: 7), Item(id: 8)], at: destination)?.cardIDs, expected)
        expectNoDifference(start.inserting([Item(id: 1)], at: .init(position: .end, collectionID: "done"))?.cardIDs, nil)
    }

    @Test func removedCardsLeaveTheOthersInPlace() throws {
        let left = try #require(Board()).removing([1, 4, 9])
        expectNoDifference(left.cardIDs, [[2, 3], [], []])
        expectNoDifference(left.location(of: 3), .init(column: 0, row: 1))
        expectNoDifference(left.cards([3, 2, 1]).map(\.id), [2, 3])
    }

    @Test func anEmptyBoardHasNoCardToFocus() throws {
        let board = try #require(Board([("todo", []), ("done", [])]))
        #expect(board.card(nearest: .init(column: 0, row: 0)) == nil)
    }
}

struct ReorderStepTests {
    @Test(arguments: [(1, [[2, 1, 3]]), (2, [[2, 1, 3], [1, 3, 2]]), (3, [[1, 3, 2]]), (9, [])] as [(Int, [[Int]])], [Axis.horizontal, .vertical]) func aStepMovesOnePlaceAndStopsAtTheEnds(
        row: (id: Int, orders: [[Int]]), axis: Axis
    ) {
        let ids = [1, 2, 3]
        #expect(ids.steps(for: row.id, along: axis).map { step in ids.map(Item.init).moving([row.id], to: step.destination)?.map(\.id) } == row.orders)
    }
}

struct OutlineTests {
    @Test(
        arguments: [
            (["b"], "e", nil, "a(c(d)) e(b) f"), (["d"], nil, "a", "d a(b c()) e() f"), (["f", "b"], "c", "d", "a(c(b f d)) e()"), (["c", "d"], nil, nil, "a(b) e() f c(d)"),
            (["a"], nil, nil, "e() f a(b c(d))"), (["a"], "a", nil, nil), (["a"], "c", nil, nil), (["b"], "f", nil, nil), (["b"], "e", "d", nil), (["g"], nil, nil, nil), ([], nil, nil, nil)
        ] as [([String], String?, String?, String?)]) func aRowMovesAnywhereButIntoItself(ids: [String], parent: String?, anchor: String?, expected: String?)
    {
        let moved = tree.moving(ids, to: .init(position: anchor.map { .before($0) } ?? .end, collectionID: parent), children: \.children)
        expectNoDifference(shape(moved), expected)
    }

    @Test func aTreeWithARepeatedRowRefusesAMoveThatWouldDropIt() {
        let repeated: [Node] = [Node("a", ["b"]), Node("c", ["b"]), "d"]
        expectNoDifference(shape(repeated.moving(["d"], to: .init(position: .end, collectionID: "a"), children: \.children)), nil)
    }

    @Test func everyStepOfARowLandsInTheTree() {
        let outline = Outline(tree, children: \.children)
        let landed = outline.rows.map { row in (row.id, outline.steps(for: row.id).map { step in shape(tree.moving([row.id], to: step.destination, children: \.children)) }) }
        expectNoDifference(
            Dictionary(uniqueKeysWithValues: landed),
            [
                "a": ["e() a(b c(d)) f"], "b": ["a(c(d) b) e() f", "a(c(d)) b e() f"], "c": ["a(c(d) b) e() f", "a(b) c(d) e() f"], "d": ["a(b c() d) e() f"],
                "e": ["e() a(b c(d)) f", "a(b c(d)) f e()", "a(b c(d) e()) f"], "f": ["a(b c(d)) f e()", "a(b c(d)) e(f)"]
            ])
    }

    @Test func matchesKeepTheirAncestors() { #expect(Outline(tree, children: \.children).includingAncestors(of: ["d", "f"]) == ["a", "c", "d", "f"]) }

    @Test func arrowsOpenCloseAndPassUnreachableRows() {
        let outline = Outline(tree, children: \.children)
        let start = (current: String?.none, expanded: Set<String>())
        let path = [RovingDelta.down, .right, .right, .down, .right, .right, .down, .down, .left, .left].reductions(start) { state, delta in
            outline.stepping(delta, from: state.current, expanded: state.expanded) { $0.id != "b" }
        }
        expectNoDifference(path.map(\.current), [nil, "a", "a", "c", "e", "e", "e", "f", "f", "f", "f"])
        expectNoDifference(path.last?.expanded, ["a", "e"])
    }

    @Test func aSectionHoldsItsRootsWithTheirNestedRows() {
        let outline = Outline(tree + ["g"], children: \.children)
        let titles: [String: LocalizedStringResource] = ["a": "Letters", "d": "Nested", "e": "Letters", "f": "Others"]
        let sections = outline.sections(of: outline.visible(expanded: ["a", "c"])) { row in titles[row.id] }
        expectNoDifference(sections.map(\.title), ["Letters", "Others", nil])
        expectNoDifference(sections.map { section in section.rows.map(\.id) }, [["a", "b", "c", "d", "e"], ["f"], ["g"]])
    }

    @Test(.timeLimit(.minutes(1))) func endsOnACycleAndOnAChainOfAnyDepth() {
        #expect(Outline([Item(id: 0)]) { card in [Item(id: (card.id + 1) % 3)] }.rows.map(\.id) == [0, 1, 2])
        let chain = Outline([Item(id: 0)]) { card in card.id < 200_000 ? [Item(id: card.id + 1)] : nil }
        #expect(chain.includingAncestors(of: [200_000]).count == 200_001)
        #expect(chain.visible(expanded: Set(0..<200_000)).count == 200_001)
    }
}

// --- [PAGINATION]

struct PageTests {
    @Test(arguments: [(1, 0, 10, 1, 1, 0..<0), (0, 25, 10, 1, 3, 0..<10), (2, 25, 10, 2, 3, 10..<20), (9, 25, 10, 3, 3, 20..<25), (2, 3, 0, 2, 3, 1..<2)]) func staysWithinItsItems(
        number: Int, items: Int, size: Int, clamped: Int, count: Int, range: Range<Int>
    ) {
        let page = Page(number: number, size: size)
        #expect(page.clamped(to: items).number == clamped)
        #expect(page.count(of: items) == count)
        #expect(page.range(in: items) == range)
    }

    @Test func aNewSizeKeepsTheFirstItemInView() async {
        await propertyCheck(
            input: Gen.int(in: 1...40), Gen.int(in: 1...60), Gen.int(in: 1...60), Gen.int(in: 1...500),
            perform: { number, size, resized, items in
                let page = Page(number: number, size: size).clamped(to: items)
                #expect(page.resized(to: resized, in: items).range(in: items).contains(page.range(in: items).lowerBound))
            }, sourceLocation: #Testing::sourceLocation)
    }
}

struct PageStripTests {
    @Test(arguments: [2, 3, 5, 40], [-1, 1]) func aStripThatWrapsGoesOnForGood(count: Int, offset: Int) throws {
        let strip = PageStrip((0..<count).map(Item.init), wraps: true)
        let order = strip.pages.map(\.id)
        let start = try #require(strip.stop(for: 0, nearest: nil))
        let end = try (1...100).reduce(start) { stop, _ in
            let next = try #require(strip.stop(offset, from: stop))
            #expect(order.firstIndex(of: next) == order.firstIndex(of: stop).map { $0 + offset })
            return strip.resting(next)
        }
        #expect(end.id == (offset * 100 % count + count) % count)
    }

    @Test(arguments: [(true, 4, 0, 1), (true, 0, 4, -1), (true, 1, 3, 2), (true, 3, 3, 0), (false, 4, 0, -4), (false, 0, 4, 4)]) func aChosenPageIsReachedTheShortWay(
        wraps: Bool, from: Int, to: Int, distance: Int
    ) throws {
        let strip = PageStrip((0..<5).map(Item.init), wraps: wraps)
        let order = strip.pages.map(\.id)
        let start = try #require(strip.stop(for: from, nearest: nil))
        let end = try #require(strip.stop(for: to, nearest: start))
        #expect(end.id == to)
        #expect(order.firstIndex(of: end) == order.firstIndex(of: start).map { $0 + distance })
    }

    @Test func aStripWithEndsStopsAtThem() throws {
        let strip = PageStrip((0..<3).map(Item.init), wraps: false)
        let ends = try [0, 2].map { id in try #require(strip.stop(for: id, nearest: nil)) }
        #expect(strip.stop(-1, from: ends[0]) == nil)
        #expect(strip.stop(1, from: ends[1]) == nil)
    }

    @Test func aPageThatIsGoneLeavesTheStripOnOneItHas() {
        let held = PageStrip((0..<5).map(Item.init), wraps: true).stop(for: 4, nearest: nil)
        #expect(PageStrip((0..<3).map(Item.init), wraps: true).stop(for: 4, nearest: held)?.id == 0)
        #expect(PageStrip([Item](), wraps: true).stop(for: 4, nearest: held) == nil)
    }

    @Test(arguments: [(3, 550, 0), (3, 577.5, 0.25), (3, 1_045, 4.5), (3, 1_100, 0), (1, -11, -0.1), (1, 0, 0)] as [(Int, CGFloat, Double)]) func thePlaceBetweenTwoPagesCountsFromTheFirst(
        laps: Int, distance: CGFloat, expected: Double
    ) { #expect(abs(PagePosition.value(at: distance, in: CGFloat(laps) * 550 - 10, spacing: 10, count: 5, laps: laps) - expected) < 0.001) }
}

// --- [ROWS_AND_CELLS]

@MainActor struct LogOutputTests {
    private let output = LogOutput<Int>()

    @Test func aLogKeepsNewestEntriesAndDropsOnlyAnEvictedSelection() {
        var log = LogBuffer<Item>()
        log.receive([Item(id: 1), Item(id: 2)], capacity: 3)
        log.selection = 2
        log.receive([Item(id: 3), Item(id: 4)], capacity: 3)
        #expect(log.rows.map(\.id) == [4, 3, 2])
        #expect(log.selection == 2)
        log.receive([Item(id: 5)], capacity: 3)
        #expect(log.selection == nil)
        log.selection = 5
        log.clear()
        #expect(log.selection == nil)
        #expect(log.rows.isEmpty)
    }

    private nonisolated static func line(_ id: Int) -> LogLine<Int> { LogLine(id: id, text: id.isMultiple(of: 3) ? "Café \(id)" : "tea \(id)") }

    @Test(arguments: [1, 7, 256, 1_000]) func aFilterHoldsForLinesThatArriveUnderIt(batch: Int) {
        output.append(contentsOf: (0..<500).map(Self.line))
        output.query = "cafe"
        (500..<2_000).chunks(ofCount: batch).forEach { output.append(contentsOf: $0.map(Self.line)) }
        let expected = (0..<2_000).filter { $0.isMultiple(of: 3) }
        expectNoDifference(output.transcript.blocks.flatMap(\.matches).map(\.line.id), expected)
        #expect(output.matchCount == expected.count)
        output.query = "cafe 1"
        expectNoDifference(output.transcript.blocks.flatMap(\.matches).map(\.line.id), expected.filter { "\($0)".hasPrefix("1") })
        output.query = "tea"
        #expect(output.matchCount == 2_000 - expected.count)
        output.query = ""
        #expect(output.matchCount == 2_000)
    }

    @Test(arguments: [1, 3, 100, 1_000], [1, 64, 900]) static func keepsTheNewestLinesWithinItsCapacity(capacity: Int, batch: Int) {
        let output = LogOutput<Int>(capacity: capacity)
        (0..<5_000).chunks(ofCount: batch).forEach { output.append(contentsOf: $0.map(Self.line)) }
        let kept = output.lines.map(\.id)
        expectNoDifference(kept, Array(5_000 - kept.count..<5_000))
        #expect(output.count == kept.count)
        #expect(output.count <= capacity)
        #expect(output.count * 4 >= capacity * 3)
    }

    @Test(
        arguments: [
            (2_000, 10, 700, "", Array(10...700)), (2_000, 700, 10, "", Array(10...700)), (2_000, 10, 700, "cafe", (10...700).filter { $0.isMultiple(of: 3) }), (1_800, 0, 300, "", Array(256...300)),
            (1_800, 5, 5, "", [])
        ] as [(Int, Int, Int, String, [Int])]) static func linesAreCopiedTogetherAsTheyAreShown(capacity: Int, anchor: Int, focus: Int, query: String, copied: [Int])
    {
        let output = LogOutput<Int>(capacity: capacity)
        output.append(contentsOf: (0..<1_800).map(Self.line))
        output.select(.init(anchor: anchor, focus: focus))
        output.query = query
        output.append(contentsOf: (1_800..<2_000).map(Self.line))
        expectNoDifference(output.selectedLines.map(\.id), copied)
        #expect((output.transcript.selection == nil) == copied.isEmpty)
    }

    @Test func aStepPassesTheLinesAFilterHides() {
        output.append(contentsOf: (0..<900).map(Self.line))
        output.query = "cafe"
        output.select(.init(anchor: 255, focus: 255))
        let shown = [(1, false), (1, true), (1, true), (-1, true), (-1, false)].map { offset, extending in (output.stepSelection(by: offset, extending: extending), output.selectedLines.map(\.id)) }
        expectNoDifference(shown.map(\.0), [258, 261, 264, 261, 258])
        expectNoDifference(shown.map(\.1), [[258], [258, 261], [258, 261, 264], [258, 261], [258]])
        output.selectAll()
        #expect(output.selectedLines.count == 300)
        #expect(output.stepSelection(by: 1, extending: false) == nil)
        output.query = "nothing"
        #expect(output.transcript.selection == nil)
    }

    @Test func theErrorsOfALogAreThoseItShows() {
        let mixed = (0..<900).map { id in LogLine(id: id, text: "\(id)", level: id.isMultiple(of: 100) ? .error : .output) }
        output.append(contentsOf: mixed.prefix(450))
        output.query = "0"
        output.append(contentsOf: mixed.dropFirst(450))
        expectNoDifference(output.transcript.blocks.flatMap(\.errors).map(\.line.id), Array(stride(from: 0, to: 900, by: 100)))
        output.query = "00"
        expectNoDifference(output.transcript.blocks.flatMap(\.errors).map(\.line.id), Array(stride(from: 100, to: 900, by: 100)))
    }

    @Test func transcriptCopyWritesOnlyUntilThePasteboardMoves() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        output.append(contentsOf: [Self.line(1), Self.line(2)])
        output.selectAll()
        let first = TranscriptCopy(output.selectedRows, time: .dateTime, onto: board.name)
        let stale = TranscriptCopy(output.selectedRows, time: .dateTime, onto: board.name)
        let text = await first.text()
        expectNoDifference(text, "tea 1\ntea 2")
        #expect(first.write(text))
        expectNoDifference(board.string(forType: .string), text)
        #expect(!stale.write("later"))
        expectNoDifference(board.string(forType: .string), text)
    }
}

struct EditableCellTests {
    private static let german = IntegerFormatStyle<Int>(locale: Locale(identifier: "de_DE"))

    @MainActor @Test func anEmptyNameStaysEditableAndAValidNameCommitsTrimmed() {
        let name = Binding(storing: "original")
        var cell = CellEdit<String>()
        cell.type("   ", over: name.wrappedValue, shown: name.wrappedValue)
        cell.commit(to: name, as: TrimmedTextFormat(), rule: .nonEmpty())
        #expect(cell.validation.isInvalid)
        #expect(name.wrappedValue == "original")
        cell.type("  new name  ", over: name.wrappedValue, shown: name.wrappedValue)
        cell.commit(to: name, as: TrimmedTextFormat(), rule: .nonEmpty())
        #expect(name.wrappedValue == "new name")
        #expect(cell.text == nil)
    }

    @MainActor private func committing(_ typed: [String], over stored: Int, changedTo synced: Int? = nil, commits: Int = 1, rule: FieldRule<Int>? = nil) -> (value: Int, text: String?, isInvalid: Bool)
    {
        var edit = CellEdit<Int>()
        typed.forEach { text in edit.type(text, over: stored, shown: Self.german.format(stored)) }
        @Binding(storing: synced ?? stored) var value: Int
        (0..<commits).forEach { _ in edit.commit(to: $value, as: Self.german, rule: rule) }
        return (value, edit.text, edit.validation.isInvalid)
    }

    @MainActor
    @Test(
        arguments: [(["12"], 12, nil), ([" 1.200 "], 1_200, nil), (["12 apples"], 5, "12 apples"), (["900"], 5, "900"), (["twelve"], 5, "twelve"), ([""], 5, ""), ([], 5, nil)]
            as [([String], Int, String?)]) func keepsWhatWasTypedUntilItIsAValue(typed: [String], stored: Int, left: String?)
    {
        let cell = committing(typed, over: 5, rule: FieldRule { $0 == 900 ? .invalid(nil) : .valid })
        #expect(cell == (stored, left, left != nil))
    }

    @MainActor @Test(arguments: [(1, 90, "6", true), (2, 6, nil, false)] as [(Int, Int, String?, Bool)]) func aNewerValueIsReplacedOnlyOnASecondReturn(
        commits: Int, stored: Int, left: String?, isInvalid: Bool
    ) { #expect(committing(["6"], over: 5, changedTo: 90, commits: commits) == (stored, left, isInvalid)) }

    @MainActor @Test func textTypedBackToWhatWasShownStoresNothing() {
        var writes: [Double] = []
        let shown = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US")).precision(.fractionLength(2))
        var edit = CellEdit<Double>()
        ["3.1", "3.14"].forEach { text in edit.type(text, over: 3.14159, shown: shown.format(3.14159)) }
        edit.commit(to: Binding(get: { 3.14159 }, set: { writes.append($0) }), as: shown, rule: nil)
        #expect(writes == [])
    }

    @MainActor @Test func aValueItsOwnerRoundsIsTaken() {
        var held: Float = 5
        var edit = CellEdit<Double>()
        let shown = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US"))
        edit.type("0.1", over: 5, shown: "5")
        edit.commit(to: Binding(get: { Double(held) }, set: { held = Float($0) }), as: shown, rule: nil)
        #expect(held == 0.1)
        #expect(edit.text == nil)
        #expect(!edit.validation.isInvalid)
    }

    @MainActor @Test func aValueItsOwnerRefusesStaysInTheCell() {
        var edit = CellEdit<Int>()
        edit.type("12", over: 5, shown: "5")
        edit.commit(to: .constant(5), as: Self.german, rule: nil)
        #expect(edit.text == "12")
        #expect(edit.validation.isInvalid)
    }
}

struct SelectionWithinTests {
    @MainActor @Test func rowsOutOfViewKeepTheirSelection() {
        @Binding(storing: [1, 2, 9]) var selected: Set<Int>
        let visible = $selected.within([1, 2, 3])
        #expect(visible.wrappedValue == [1, 2])
        visible.wrappedValue = [3]
        #expect(selected == [3, 9])
    }
}
