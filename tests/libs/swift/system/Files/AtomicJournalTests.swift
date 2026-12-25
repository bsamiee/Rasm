internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct AtomicJournalTests {
    @Test func loadsNothingFromAnAbsentFileAndNamesATornOne() throws {
        let path = try TemporaryFolder.current.path.appending("journal.json")
        let journal = AtomicJournal<Int>(path: path, encoder: JSONEncoder(), decoder: JSONDecoder())
        expectNoDifference(try journal.load(), [])
        try Data("[1, 2".utf8).write(to: path.url)
        let failure = #expect(throws: FileError.self) { try journal.load() }
        expectNoDifference(failure?.reason[case: \.decoding]?.at, path)
        try journal.remove()
        expectNoDifference(try journal.load(), [])
        try journal.remove()
    }
}
