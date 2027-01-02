internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Foundation
internal import Interface
internal import OrderedCollections
internal import PropertyBased
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Row: Identifiable, Equatable, Sendable { let id: Int }

private struct Nest: Identifiable, Equatable, Sendable {
    let id: Int
    var children: [Self]?
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DragDropTests {
    @MainActor @Test(.temporaryFolder, arguments: [false, true]) func aFileDropRechecksTheCopyMaskAndDeliversInSourceOrder(multiple: Bool) throws {
        func target(in view: NSView) -> NSView? { view.registeredDraggedTypes.contains(.fileURL) ? view : view.subviews.firstNonNil { target(in: $0) } }
        let drag = SuppliedDrag(sequence: 1)
        drag.files = try ["a.txt", "b.txt"].map { name in try TemporaryFolder.current.url.appending(path: name) }
        try drag.files.forEach { file in try Data().write(to: file) }
        var delivered: [[URL]] = []
        let field = Color.clear.fileDropTarget(policy: .init(allowedContentTypes: [.plainText], allowsMultiple: multiple)) { files in
            delivered.append(files)
            return true
        }
        let host = Offscreen().host(field, size: CGSize(width: 100, height: 50))
        defer { withExtendedLifetime(host) {} }
        let receiver = try #require(target(in: host))
        drag.numberOfValidItemsForDrop = 9
        drag.draggingSourceOperationMask = .move
        let refused = receiver.draggingEntered(drag)
        expectNoDifference(refused, [])
        expectNoDifference(drag.numberOfValidItemsForDrop, 9)
        drag.draggingSourceOperationMask = .copy
        let updates = [receiver.draggingUpdated(drag), receiver.draggingUpdated(drag)]
        expectNoDifference(updates, [.copy, .copy])
        expectNoDifference(drag.numberOfValidItemsForDrop, multiple ? 2 : 1)
        expectNoDifference(drag.enumerations, 1)
        #expect(receiver.performDragOperation(drag))
        expectNoDifference(drag.enumerations, 2)
        expectNoDifference(delivered, [multiple ? drag.files : [drag.files[0]]])
    }

    @MainActor @Test(arguments: ["", ".", "..", "path/item.txt", "bad\0name"]) func aFilePromiseRequiresOneUsableFilename(name: String) {
        let promise = FilePromise(contentType: .plainText, fileName: name) { _ in }
        #expect(promise == nil)
    }

    @Test(
        arguments: [
            ([], false, [.json, .swiftSource, .png, .applicationBundle]), ([], true, [.json, .swiftSource, .png, .applicationBundle, .folder, .directory]),
            ([.sourceCode, .json], false, [.json, .swiftSource]), ([.package], false, [.applicationBundle]), ([.plainText], true, [.swiftSource, .folder, .directory])
        ] as [([UTType], Bool, [UTType])]) func aFieldTakesWhatItsTypesCoverAndFoldersOnlyWhereItSaysSo(allowed: [UTType], allowsDirectories: Bool, taken: [UTType])
    {
        let policy = FileDropPolicy(allowedContentTypes: allowed, allowsDirectories: allowsDirectories)
        let offered: [UTType] = [.json, .swiftSource, .png, .applicationBundle, .folder, .directory]
        expectNoDifference(offered.filter(policy.accepts), taken)
    }

    @Test(.temporaryFolder) func aSingleFileFieldTakesTheFirstFileAlone() throws {
        let files = try ["a.txt", "b.txt"].map { name in try TemporaryFolder.current.url.appending(path: name) }
        try files.forEach { file in try Data().write(to: file) }
        expectNoDifference(FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: false, allowsMultiple: false).accepted(files), Array(files.prefix(1)))
        expectNoDifference(FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: false, allowsMultiple: true).accepted(files), files)
    }

    @Test(arguments: [(2, [20, 21], [1, 20, 21, 3]), (2, [], [1, 3]), (9, [20], [1, 2, 3])] as [(Int, [Int], [Int])]) func aRowGivesItsPlaceToTheOnesThatReplaceIt(
        id: Int, replacements: [Int], expected: [Int]
    ) {
        let rows = [1, 2, 3].map { id in Nest(id: id) }
        expectNoDifference(rows.replacing(id, with: replacements.map { id in Nest(id: id) }, children: \.children).map(\.id), expected)
        let nested = [Nest(id: 0, children: rows)].replacing(id, with: replacements.map { id in Nest(id: id) }, children: \.children)
        expectNoDifference(nested.map { row in row.children?.map(\.id) }, [expected])
    }

    @Test func aValueMovesByItsChosenKeyAndAnAmbiguousMoveDoesNothing() {
        let before = ReorderDifference<String, String>.Destination(position: .before("a"), collectionID: "letters")
        expectNoDifference(["a", "b", "c"].moving(["c"], to: before, id: \.self), ["c", "a", "b"])
        #expect(["a", "b", "b"].moving(["b"], to: before, id: \.self) == nil)
        #expect(["a", "b"].moving(["b", "b"], to: before, id: \.self) == nil)
    }

    @Test func aMoveKeepsEveryRowAndSetsTheMovedOnesDownTogether() async {
        await propertyCheck(
            input: Gen.int(in: 0...12), Gen.int(in: -1...13).set(ofAtMost: 0...5), Gen.int(in: 0...13),
            perform: { count, sources, anchor in
                let ids = Array(0..<count)
                let rest = ids.filter { !sources.contains($0) }
                let index = rest.firstIndex(of: anchor) ?? rest.endIndex
                let isMove = !sources.isEmpty && sources.isSubset(of: ids) && !sources.contains(anchor)
                let moved = ids.map(Row.init).moving(sources.sorted(by: >), to: ReorderDifference<Int, String>.Destination(position: anchor < count ? .before(anchor) : .end, collectionID: "rows"))
                expectNoDifference(moved?.map(\.id), isMove ? Array(rest[..<index]) + sources.sorted() + Array(rest[index...]) : nil)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            ([10], "done", 12, ["todo": [11], "done": [10, 12]]), ([12, 11], "todo", 10, ["todo": [11, 12, 10], "done": []]), ([10], "lost", nil, nil), ([13], "done", nil, nil),
            ([10], "done", 11, nil), ([], "done", nil, nil)
        ] as [([Int], String, Int?, OrderedDictionary<String, [Int]>?)]) func rowsMoveBetweenSections(ids: [Int], section: String, anchor: Int?, expected: OrderedDictionary<String, [Int]>?)
    {
        let sections: OrderedDictionary<String, [Row]> = ["todo": [Row(id: 10), Row(id: 11)], "done": [Row(id: 12)]]
        expectNoDifference(sections.moving(ids, to: .init(position: anchor.map { .before($0) } ?? .end, collectionID: section))?.mapValues { rows in rows.map(\.id) }, expected)
    }
}
