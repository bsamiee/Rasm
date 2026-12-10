internal import CustomDump
internal import Foundation
internal import Interaction
internal import OrderedCollections
internal import SwiftUI
internal import Testing
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

private struct TestRow: Identifiable, Equatable {
    let id: Int
    let title: String
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct DragDropTests {
    @Test
    func fileDropPolicyFiltersFilesPackagesDirectoriesAndTypes() {
        let policy = FileDropPolicy(
            allowedContentTypes: [.swiftSource, .json],
            allowsDirectories: false,
            allowsMultiple: true,
        )

        #expect(policy.accepts(FileCandidateMetadata(isRegularFile: true, isDirectory: false, isPackage: false, contentType: .swiftSource)))
        #expect(!policy.accepts(FileCandidateMetadata(isRegularFile: true, isDirectory: false, isPackage: false, contentType: .png)))
        #expect(!policy.accepts(FileCandidateMetadata(isRegularFile: false, isDirectory: true, isPackage: false, contentType: .folder)))
        expectNoDifference(policy.selectableTypes, [.swiftSource, .json])

        let packagePolicy = FileDropPolicy(allowedContentTypes: [.package], allowsDirectories: false)
        #expect(packagePolicy.accepts(FileCandidateMetadata(isRegularFile: false, isDirectory: true, isPackage: true, contentType: .package)))

        let directoryPolicy = FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: true)
        #expect(directoryPolicy.accepts(FileCandidateMetadata(isRegularFile: false, isDirectory: true, isPackage: false, contentType: .folder)))
        expectNoDifference(directoryPolicy.selectableTypes, [.plainText, .directory])
    }

    @Test
    func reorderDifferenceMovesSingleAndMultiCollectionItems() throws {
        var rows = [
            TestRow(id: 1, title: "One"),
            TestRow(id: 2, title: "Two"),
            TestRow(id: 3, title: "Three"),
            TestRow(id: 4, title: "Four"),
        ]
        let ids = rows.map(\.id)

        let noop = ReorderDifference<Int, ReorderableSingleCollectionIdentifier>.move(
            sources: [1, 2],
            position: .before(3),
            in: ids,
        )
        let isNoopNil = noop == nil
        #expect(isNoopNil)

        let plan = try #require(
            ReorderDifference<Int, ReorderableSingleCollectionIdentifier>.move(
                sources: [1, 3],
                position: .end,
                in: ids,
            )
        )
        expectNoDifference(plan.from, IndexSet([0, 2]))
        expectNoDifference(plan.to, 4)

        ReorderDifference<Int, ReorderableSingleCollectionIdentifier>.apply(
            sources: [1, 3],
            position: .end,
            to: &rows,
        )
        expectNoDifference(rows.map(\.id), [2, 4, 1, 3])

        var board: OrderedDictionary<String, [TestRow]> = [
            "todo": [TestRow(id: 10, title: "A"), TestRow(id: 11, title: "B")],
            "done": [TestRow(id: 12, title: "C")],
        ]
        ReorderDifference<Int, String>.apply(
            sources: [10],
            position: .before(12),
            to: &board,
            targetCollection: "done",
        )
        expectNoDifference(board["todo"]?.map(\.id), [11])
        expectNoDifference(board["done"]?.map(\.id), [10, 12])

        let duplicateSources = ReorderDifference<Int, ReorderableSingleCollectionIdentifier>.move(
            sources: [2, 2],
            position: .end,
            in: [1, 2, 3],
        )
        let isDuplicateNil = duplicateSources == nil
        #expect(isDuplicateNil)
    }

    @Test
    func fileDropPolicySupportsTypedThrowsAndSingleSelectionCap() throws {
        enum DropError: Error, Equatable {
            case rejected
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: "InteractionDrop-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record(error)
            }
        }

        let fileA = directory.appending(path: "a.txt")
        let fileB = directory.appending(path: "b.txt")
        try Data("a".utf8).write(to: fileA)
        try Data("b".utf8).write(to: fileB)

        let singlePolicy = FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: false, allowsMultiple: false)
        let accepted = singlePolicy.accepted([fileA, fileB])
        expectNoDifference(accepted, [fileA])

        #expect(throws: DropError.rejected) {
            try singlePolicy.withAcceptedFiles([fileA], url: \.self) { _ throws(DropError) in
                throw DropError.rejected
            }
        }
    }
}
