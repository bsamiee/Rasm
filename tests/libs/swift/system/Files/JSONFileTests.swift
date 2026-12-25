internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct JSONFileTests {
    @Test func aFileHoldsNothingBeforeItIsWrittenAndAfterItIsRemoved() throws {
        let file = JSONFile<[Int]>(try TemporaryFolder.current.url.appending(component: "journal.json"))
        let absent = try file.read()
        try file.write([1, 2])
        let written = try file.read()
        try file.remove()
        expectNoDifference([absent, written, try file.read()], [nil, [1, 2], nil])
    }

    @Test func aTornFileIsAFailureThatNamesIt() throws {
        let path = try TemporaryFolder.current.path.appending("journal.json")
        try Data("[1, 2".utf8).write(to: path.url)
        let failure = #expect(throws: FileError.self) { try JSONFile<[Int]>(path.url).read() }
        expectNoDifference(failure?[case: \.decoding]?.at, path)
    }

    @Test func removingSaysWhetherAFileWasThere() throws {
        let file = JSONFile<[Int]>(try TemporaryFolder.current.url.appending(component: "journal.json"))
        try file.write([1])
        expectNoDifference(try [file.remove(), file.remove()], [true, false])
    }
}
