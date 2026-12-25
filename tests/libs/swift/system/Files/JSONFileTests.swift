internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct JSONFileTests {
    @Test func loadsNothingFromAnAbsentFileAndNamesATornOne() throws {
        let path = try TemporaryFolder.current.path.appending("journal.json")
        let file = JSONFile<[Int]>(path.url)
        expectNoDifference(try file.read(), nil)
        try Data("[1, 2".utf8).write(to: path.url)
        let failure = #expect(throws: FileError.self) { try file.read() }
        expectNoDifference(failure?[case: \.decoding]?.at, path)
        try file.write([1, 2])
        expectNoDifference(try file.read(), [1, 2])
        expectNoDifference(try [file.remove(), file.remove()], [true, false])
        expectNoDifference(try file.read(), nil)
    }
}
