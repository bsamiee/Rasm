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

// --- [TESTS] ---------------------------------------------------------------------------

struct DragDropTests {
    @Test func fileDropPolicyFiltersFilesPackagesDirectoriesAndTypes() {
        let policy = FileDropPolicy(allowedContentTypes: [.swiftSource, .json], allowsDirectories: false, allowsMultiple: true)

        #expect(policy.accepts(FileCandidateMetadata(isRegularFile: true, isDirectory: false, isPackage: false, contentType: .swiftSource)))
        #expect(!policy.accepts(FileCandidateMetadata(isRegularFile: true, isDirectory: false, isPackage: false, contentType: .png)))
        #expect(!policy.accepts(FileCandidateMetadata(isRegularFile: false, isDirectory: true, isPackage: false, contentType: .folder)))
        expectNoDifference(policy.selectableTypes, [.swiftSource, .json])

        let packagePolicy = FileDropPolicy(allowedContentTypes: [.package], allowsDirectories: false)
        #expect(packagePolicy.accepts(FileCandidateMetadata(isRegularFile: false, isDirectory: true, isPackage: true, contentType: .package)))

        let directoryPolicy = FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: true)
        #expect(directoryPolicy.accepts(FileCandidateMetadata(isRegularFile: false, isDirectory: true, isPackage: false, contentType: .folder)))
        expectNoDifference(directoryPolicy.selectableTypes.filter { type in UTType.applicationBundle.conforms(to: type) }, [])
    }

    @Test(.temporaryFolder) func aSingleFileFieldTakesTheFirstFileAlone() throws {
        let files = try ["a.txt", "b.txt"].map { name in try TemporaryFolder.current.url.appending(path: name) }
        try files.forEach { file in try Data().write(to: file) }
        expectNoDifference(FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: false, allowsMultiple: false).accepted(files), Array(files.prefix(1)))
        expectNoDifference(FileDropPolicy(allowedContentTypes: [.plainText], allowsDirectories: false, allowsMultiple: true).accepted(files), files)
    }

    @Test func aMoveKeepsEveryRowAndSetsTheMovedOnesDownTogether() async {
        await propertyCheck(
            input: Gen.int(in: 0...12), Gen.int(in: -1...13).set(ofAtMost: 0...5), Gen.int(in: 0...13),
            perform: { count, sources, anchor in
                let ids = Array(0..<count)
                let rest = ids.filter { !sources.contains($0) }
                let index = rest.firstIndex(of: anchor) ?? rest.endIndex
                let isMove = !sources.isEmpty && sources.isSubset(of: ids) && !sources.contains(anchor)
                let moved = ids.map(Row.init).moving(sources.shuffled(), to: ReorderDifference<Int, String>.Destination(position: anchor < count ? .before(anchor) : .end, collectionID: "rows"))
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
